-- :w of a notebook runs the save events a file write runs.
--
-- A notebook is saved by jupynvim's BufWriteCmd, which used to fire neither
-- BufWritePre nor BufWritePost, so no hook of an editor setup ran: format on
-- save (vim.lsp.buf.format in a BufWritePre autocmd, LazyVim's autoformat,
-- conform.nvim), Neovim's willSave, willSaveWaitUntil and didSave for a
-- language server, a server that acts on save (ruff with lint.run = "onSave").
-- M._bufwrite (lua/jupynvim/init.lua) now fires BufWritePre before the buffer
-- is read for the save and BufWritePost after a save that succeeded, for a
-- notebook and for a jupynvim:// file, and lua/jupynvim/lsp/format.lua makes
-- conform.nvim format a notebook's code view (never the rendered notebook) and
-- run its own format_on_save and format_after_save for it.
--
-- Every case runs in a Neovim of its own (a child started with `nvim -l`, in the
-- suite's isolation) and saves with a real command: :w, :update, :wall, :wqa,
-- :x, :wq, :xall. The child records what happens (the save events with the
-- notebook's file on disk at each, the notifications, the rows) in files of its
-- case folder; the checks run here, in the parent, on those files, on the
-- notebook read back from disk and on the log of the fake language server
-- (tests/lib/lsp/fake_server.py --edits --save), which is a process of its own.
-- conform.nvim is a stand-in (tests/fixtures/lsp/conform), written from its
-- public behavior.
--
--   W1  BufWritePre once before the buffer is read (a user autocmd that edits
--       a code row: the file has the edit) and BufWritePost once after, <afile>
--       the notebook's name, for :w, :update, :wall, :wqa, :x, :wq and :xall,
--       and for :w in cell command mode
--   W2  a failed save (the backend refuses the save, the file on disk was
--       unread) fires BufWritePre only
--   W3  Neovim's save hooks: text mode (willSave, willSaveWaitUntil with its
--       edit through the code rows, didSave with the code view), notebook mode
--       (notebookDocument/didSave)
--   W4  a BufWritePre autocmd that calls vim.lsp.buf.format(): text mode, and in
--       notebook mode one request per code cell, whole document, a range and
--       several ranges, in both cell modes; a server that does not answer the
--       method is not asked
--   W5  conform.nvim driven LazyVim's way (a BufWritePre autocmd calling
--       conform.format): the code is formatted, the formatter never reads a
--       separator or a markdown row, no error, markdown intact; lsp_format
--       never, fallback, prefer, first and last; conform loaded late (lazy.nvim's
--       LazyLoad event, or only at the save)
--   W5c conform's formatters are told the file next to the notebook
--       (<notebook>.ipynb.py in its folder) wherever Neovim was started: the
--       availability check, a run reading stdin, a run reading a temporary file
--   W5d a notebook's language_info.file_extension that is not a plain extension
--       (a path) is not taken for the names next to the notebook (conform's file
--       and temporary file, the plugins' scratch, a text-mode server's format
--       document); an R kernel's plain .r still is
--   W6  conform's own format_on_save and format_after_save (the stand-in's
--       callbacks skip a notebook's buffer type; jupynvim runs them with the
--       options conform keeps)
--   W7  a hook that errors: the file is saved, one ERROR after
--   W8  a hook that writes the buffer again: each event fires once per outer
--       write, the file holds the final text
--   W9  a notebook on a remote and a jupynvim:// file fire both events; a
--       notebook on a remote is named in them by its address
--       (jupynvim://<alias><path>, never a path a hook reads as one of this
--       machine: LazyVim's auto_create_dir leaves it alone), and its own
--       hooks (a language server's, conform's) still run
--   W21 to W24 (T22, F20)  the hooks that make the folder of a file on save (the one-line snippet
--       `autocmd BufWritePre * call mkdir(expand("<afile>:p:h"), "p")`, vim-mkdir, LazyVim's auto_create_dir,
--       AstroNvim's create_dir, a snippet that checks <afile> and 'buftype') on the save of a notebook or a file of
--       another machine: while the events of a notebook of a remote run its buffer is named by its address
--       (jupynvim://<alias><path>), every LSP URI of it stays its file URI, and nothing of that stays
--       (init.lua as_address, lsp/init.lua wrap_uris)
--       W21 each hook set (NAIVE and VMKDIR together, each alone, LazyVim's, AstroNvim's, the snippet that checks
--           <afile>, all five) on a local notebook, a notebook on a remote whose folder is under a file here (E739
--           on every OS) and whose folders could be made here, and a jupynvim:// file, command and edit mode: no
--           folder made anywhere, nothing at WARN or ERROR, the hook defined after them ran once per :w, the file
--           saved; vim-mkdir from the provisioned folder (the pinned plugin) with JUPYNVIM_TEST_LSP_ENV, the
--           same script from a file of the case without it
--       W22 the guards of T16: LazyVim's and AstroNvim's hooks skip the address, conform's format on save gives its
--           formatter the notebook's own name, Neovim's willSave, willSaveWaitUntil and didSave (and the
--           notebook protocol's didSave) name the file URI, a save is no rename (across two saves the server is
--           told no close and no open, text and notebook mode; with basedpyright the diagnostics stay on the
--           screen), T18's formatter.nvim scratch is named after the notebook's own name (formatter.nvim and
--           basedpyright need JUPYNVIM_TEST_LSP_ENV)
--       W23 no trace after a save: the name, the buffer list, each window's alternate file, 'autochdir',
--           'eventignore', the working folder, `[Not edited]`; :w, :wall (the notebook in another window, in no
--           window, with a local notebook) and a hook that raises; the file URI inside every hook; while a hook
--           waits, a server that attaches stays attached and is opened once across two saves, a root walk
--           starts from the notebook's folder, diagnostics a server publishes land on the notebook
--       W24 what a hook reads: %, nvim_buf_get_name(0), <afile> are the address for a notebook of a remote and the
--           path for a local one, in BufWritePre and BufWritePost, both cell modes
--   W25 to W27  format on :w by a text-mode server that formats like black (the fake's --fmt-black) goes through
--       the format document of lsp/textformat.lua (T26, F24): the code lands in its own cells, the markdown is as it was:
--       W25 a user BufWritePre autocmd calling vim.lsp.buf.format() (S5, command mode); W26 LazyVim's way (conform with no
--       command-line formatter, the server's formatting as the fallback; S1, edit mode); W27 a notebook on a remote
--       (the format document is named by the URI the server holds for the notebook); W25 and W26 again after a cell was run
--       (output rows the server never saw, S5, S1, C3, both modes)
--   W10 to W15  what a save hook may change in a notebook: the source rows of
--       code cells, and no other row (a markdown cell's hard break, a separator,
--       an output row keep their text), in cell edit mode and in command mode,
--       whatever the hook edits with and without an error, a warning or an
--       E-number (lsp/savehooks.lua, one place for every synchronous hook)
--       W10 a trailing-whitespace strip (Vimscript, and the shape of
--           MiniTrailspace.trim and vim-better-whitespace)
--       W11 nvim_buf_set_lines and setline, rows added in a code cell (kept)
--           and in a markdown cell (put back), rows taken away; W11b a hunk
--           that mixes a code row with other rows is put back whole and said
--           once at WARN, the other hunks kept
--       W12 normal! gg=G with 'indentexpr' and retab
--       W13 a BufWritePost or BufWritePre hook that removes the trailing blank
--           rows: the rows are back, the INFO line is logged, no "4 fewer lines"
--       W14 one typed u after the save gives the rows as they were before it;
--           a hook's work on rows outside the code cells leaves no trace a file
--           of the code view would not show: no undo step for a hook that
--           changed no code row (one u takes back the user's edit), the cursor
--           and view kept, u after a change of a code row on that row, no
--           line-count report of the hook's command (:w, :wall, a hook that
--           raises; 'report' back after the save, or what a hook set it to)
--       W15 a notebook on a remote as W10; a jupynvim:// file stays as the hook
--           left it (its rows are the file) and gives the hook's report
--   W16 to W20  nothing but the save's own work writes a notebook while its save events run
--       (the frame clock is held from the start of each event until its work has ended, a cell action in
--       flight lands before the first event: notebook/frame.lua Frame.hold, init.lua fire_save_event and
--       M._bufwrite; tests/lib/lsp/outputs.lua makes outputs arrive as a kernel's events do)
--       W16 a hook that waits (vim.wait 300 ms) while outputs arrive and then edits c1: BufWritePre and
--           BufWritePost, edit and command mode, local and (BufWritePre) a notebook on a remote; each writer
--           of a notebook's rows asked inside the wait, one by one (kernel events of every kind, the frame
--           clock's stages, a widget's keep-clean sync, the busy ticker); a hook that raises after waiting (the
--           hold is given back); probes: the refresh paths and willSaveWaitUntil, and the control
--           vim.fn.system (no wait: no frame in it)
--       W17 the other waits of a hook, with outputs arriving in them: conform's format_on_save with a formatter that
--           waits, a hook that calls conform.format, vim.lsp.buf.format() and request_sync (a text-mode and a
--           notebook-mode server), a server's workspace/applyEdit
--       W18 a cell action typed with :w (delete, add above and below, paste, move), its reply 200 ms late,
--           a hook that waits 500 ms
--       W19 :wall on two notebooks with waiting hooks, and a hook that writes another notebook (holds nest)
--       W20 a real kernel prints 30 lines 0.05 s apart while a hook waits 1200 ms
--   Y5  an asynchronous conform formatter (format({ async = true }) by hand, with a range, and format_after_save
--       on :w) whose result comes after outputs were drawn: applied on the rows now, no `concurrent modification`;
--       the control, a code row typed meanwhile, gets conform's message and nothing is applied (F19)
--   B14 budget: the save events add at most 0.1 ms to a write (no autocmd, no
--       client, the backend call stubbed)
--   B15 budget: the guard adds at most 0.5 ms to a write when a hook that
--       changes nothing is registered, and puts back the rows of a hook that
--       trims every row of a 100-cell, 2,000-row notebook (in an undo step of
--       its own, as at a save) in at most 10 ms
--   B24 budget: the rename window around one save event of a notebook of a remote with no hook (both renames, the
--       alternate file put back, the leftover buffer wiped, the folder check) takes at most 1 ms (median of 1,000
--       events); the entry of a local notebook's event adds at most 0.01 ms
--   R   real servers (JUPYNVIM_TEST_LSP_ENV): ruff formats each code cell on :w,
--       ruff with lint.run = "onSave" reports after :w, pylsp is sent didSave
--       with the code view
--
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET) a timed check
-- over its limit is deferred, as in tests/spec/lsp/edit_spec.lua.
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/save_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.
-- (JNV_SAVE_ONLY=<Lua pattern> runs only the cases whose name matches it)

local SELF = debug.getinfo(1, "S").source:gsub("^@", "")
local CASE = vim.env.JNV_SAVE_CASE
local ROOT = CASE and vim.fn.getcwd() or vim.fn.getcwd()
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(ROOT)

local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local CONFORM = ROOT .. "/tests/fixtures/lsp/conform"
local CORE = vim.env.JUPYNVIM_TEST_CORE or (ROOT .. "/core/target/release/jupynvim-core")

local SEL_PY = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }

-- the notebook of most cases: c1 and c3 are code (unformatted: `x=1`), m2 markdown
local SRC = {
  { "code", "x=1\ny=2", id = "c1" },
  { "markdown", "# notes", id = "m2" },
  { "code", "z=3\nprint(z)", id = "c3" },
}

-- ═══════════════════════════════════════════════════════════════════════════
-- the cases: { run = function(H) (in the child), verify = function(R, V) (here) }
-- ═══════════════════════════════════════════════════════════════════════════
local CASES, ORDER = {}, {}
local function case(name, c)
  CASES[name] = c
  ORDER[#ORDER + 1] = name
end

-- ── the child: what a case may use ──────────────────────────────────────────
local function make_child(notes)
  local J = require("jupynvim")
  local NB = require("jupynvim.notebook")
  local CM = require("jupynvim.notebook.cellmode")
  local dir = vim.env.JNV_SAVE_DIR
  local H = { dir = dir, J = J, NB = NB, CM = CM, notes = notes, set_values = {}, fake_n = 0 }

  local function append(file, rec)
    local f = assert(io.open(dir .. "/" .. file, "a"))
    f:write(vim.json.encode(rec) .. "\n")
    f:close()
  end

  function H.set(k, v) H.set_values[k] = v end
  function H.wait(fn, ms) return vim.wait(ms or 5000, fn, 10) end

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

  -- (`meta`: the notebook's metadata, a Python kernel's when nil)
  function H.nb(cells, name, meta)
    local p = ("%s/%s.ipynb"):format(dir, name or "nb")
    local cs = {}
    for i, c in ipairs(cells or SRC) do
      local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
      if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
      cs[#cs + 1] = cc
    end
    local f = assert(io.open(p, "w"))
    f:write(vim.json.encode({
      cells = cs, nbformat = 4, nbformat_minor = 5,
      metadata = meta or { kernelspec = { display_name = "python", language = "python", name = "python3" },
                           language_info = { name = "python" } },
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

  -- the 0-based rows of each cell's source, from the separator rows alone: { [id] = { start, stop } }
  function H.cell_rows(buf)
    local nb = NB.get(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local list, cur = {}, { start = 0 }
    for r0 = 0, #lines - 1 do
      local l = lines[r0 + 1]
      if l == NB.CELL_SEP then
        cur.stop = cur.stop or r0
        list[#list + 1] = cur
        cur = { start = r0 + 1 }
      elseif l == NB.OUT_SEP then
        cur.stop = cur.stop or r0
      end
    end
    cur.stop = cur.stop or #lines
    list[#list + 1] = cur
    local by = {}
    for i, c in ipairs(list) do
      local m = nb.cells[i]
      by[m and m.id or ("cell" .. i)] = c
    end
    return by
  end

  -- the code view a server is sent, written from the buffer's own rows: every row that
  -- is no source row of a code cell blank, the trailing blank rows dropped, a final "\n"
  function H.code_view(buf)
    local nb = NB.get(buf)
    local rows = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local view = {}
    for i = 1, #rows do view[i] = "" end
    local R = H.cell_rows(buf)
    for _, c in ipairs(nb.cells) do
      local r = R[c.id]
      if r and c.cell_type == "code" then
        for row = r.start, r.stop - 1 do view[row + 1] = rows[row + 1] end
      end
    end
    while #view > 0 and view[#view] == "" do view[#view] = nil end
    return #view == 0 and "" or (table.concat(view, "\n") .. "\n")
  end

  -- the user's own hook: BufWritePre edits the first row of c1 (needs edit mode)
  function H.hook_edit_c1(buf, event, text)
    vim.api.nvim_create_autocmd(event or "BufWritePre", {
      group = vim.api.nvim_create_augroup("save_spec_hook_" .. (event or "BufWritePre"), { clear = true }),
      pattern = "*",
      callback = function(a)
        if a.buf ~= buf then return end
        local r = H.cell_rows(buf).c1.start
        vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { text or "x=1  # hook" })
      end,
    })
  end

  -- record every save event, with the buffer, the notebook's rows and the file on disk at that moment
  function H.record(path, buf, reader)
    local g = vim.api.nvim_create_augroup("save_spec_record", { clear = true })
    for _, ev in ipairs({ "BufWritePre", "BufWritePost" }) do
      vim.api.nvim_create_autocmd(ev, {
        group = g, pattern = "*",
        callback = function(a)
          local rec = {
            event = ev, afile = vim.fn.expand("<afile>"), amatch = vim.fn.expand("<amatch>"), match = a.match, file = a.file,
            abuf = a.buf, modified = vim.bo[a.buf].modified,
            rows = vim.api.nvim_buf_get_lines(a.buf, 0, -1, false),
          }
          if reader then rec.disk = reader() elseif path then rec.disk = H.disk(path) end
          if buf and a.buf == buf and NB.get(buf) then rec.code_view = H.code_view(buf) end
          append("events.jsonl", rec)
        end,
      })
    end
  end

  -- a fake language server (a process of its own, in the case's folder) that serves every python
  -- notebook: `mode` "text" (it holds the code view) or "notebook" (it holds the cells)
  function H.fake(mode, flags, caps_override)
    H.fake_n = H.fake_n + 1
    local name = ("sfake%d"):format(H.fake_n)
    local log = ("%s/%s.log"):format(dir, name)
    local caps = {
      textDocumentSync = { openClose = true, change = 2 },
      renameProvider = true,
      codeActionProvider = { resolveProvider = true },
      documentFormattingProvider = true,
      documentRangeFormattingProvider = true,
      completionProvider = { resolveProvider = false },
    }
    if mode == "notebook" then caps.notebookDocumentSync = { notebookSelector = SEL_PY, save = true } end
    for k, v in pairs(caps_override or {}) do caps[k] = v end
    local cmd = { "python3", "-I", FAKE, "--log", log, "--caps", vim.json.encode(caps), "--name", name, "--edits" }
    for _, f in ipairs(flags or {}) do cmd[#cmd + 1] = f end
    vim.lsp.config(name, { cmd = cmd, filetypes = { "python" }, root_dir = dir })
    vim.lsp.enable(name)
    H.set("fake_log", log)
    return name, log
  end

  function H.client(buf, name)
    H.wait(function()
      local c = vim.lsp.get_clients({ bufnr = buf, name = name })[1]
      return c ~= nil and c.initialized
    end, 8000)
    local c = vim.lsp.get_clients({ bufnr = buf, name = name })[1]
    if c then
      local uri = vim.uri_from_bufnr(buf)
      H.wait(function()
        local res = c:request_sync("fake/state", {}, 5000, buf)
        local st = res and res.result
        return st and (st.documents[uri] ~= nil or st.nb[uri] ~= nil)
      end, 6000)
    end
    return c
  end

  -- stand-in for conform.nvim on the runtime path, set up with `opts`
  function H.conform(opts)
    vim.opt.runtimepath:prepend(CONFORM)
    local conform = require("conform")
    conform.setup(opts or {})
    return conform
  end

  -- the real servers `names` (tests/lib/lsp/servers.lua, the folder JUPYNVIM_TEST_LSP_ENV names) enabled in the
  -- case's folder, a project of its own (pyproject.toml, the kernel's .venv) with a home of its own
  function H.real(names, extra)
    local ENV = vim.env.JUPYNVIM_TEST_LSP_ENV
    local S = dofile(ROOT .. "/tests/lib/lsp/servers.lua")
    vim.fn.mkdir(dir .. "/home", "p")
    vim.env.HOME = dir .. "/home"
    for _, n in ipairs(names) do S.prepare_env(ENV, n) end
    vim.uv.fs_symlink(ENV .. "/pykernel", dir .. "/.venv")
    local f = assert(io.open(dir .. "/pyproject.toml", "w"))
    f:write('[project]\nname = "p"\nversion = "0"\n')
    f:close()
    vim.cmd.cd(vim.fn.fnameescape(dir))
    for _, n in ipairs(names) do
      local cfg = S.config(n, ENV, dir)
      if extra and extra[n] then cfg = vim.tbl_deep_extend("force", cfg, extra[n]) end
      vim.lsp.config(n, cfg)
      vim.lsp.enable(n)
    end
  end

  -- the client `name` of `buf`, once it is initialized
  function H.real_client(buf, name)
    H.wait(function()
      local c = vim.lsp.get_clients({ bufnr = buf, name = name })[1]
      return c ~= nil and c.initialized
    end, 40000)
    return vim.lsp.get_clients({ bufnr = buf, name = name })[1]
  end

  function H.finish()
    if H.finished then return end
    H.finished = true
    local f = assert(io.open(dir .. "/result.json", "w"))
    f:write(vim.json.encode({ notes = notes, set = H.set_values, error = H.error }))
    f:close()
  end

  return H
end

local function child_main()
  local case_ = CASES[CASE]
  vim.fn.mkdir(vim.env.JNV_SAVE_DIR, "p")
  local notes = {}
  vim.notify = function(m, l) notes[#notes + 1] = { tostring(m), l } end
  local J = require("jupynvim")
  -- the remote profile of the W9 cases: a backend started through `env`, with a home of its own
  local rhome = vim.env.JNV_SAVE_DIR .. "/rhome"
  local userbase = vim.trim(vim.fn.system({ vim.env.JNV_KERNEL_PYTHON or "python3", "-c", "import site; print(site.getuserbase())" }))
  J.setup({
    log_level = "info", core_path = CORE, auto_install = false, auto_venv = false,
    remote = { stub = { host = "stub.invalid",
                        transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. rhome, "PYTHONUSERBASE=" .. userbase, CORE } } },
  })
  vim.cmd("filetype plugin on")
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

-- a notebook (R.ipynb) or a text file (x.txt) in the home of the remote of this case, opened as a user opens it
local function remote_child(H, what, cells, text)
  local rhome = H.dir .. "/rhome"
  vim.fn.mkdir(rhome, "p")
  local p = H.nb(cells, "R")
  vim.fn.rename(p, rhome .. "/R.ipynb")
  local f = assert(io.open(rhome .. "/x.txt", "w"))
  f:write(text or "one\ntwo\n")
  f:close()
  H.set("rhome", rhome)
  local start_kernel = H.J.start_kernel
  H.J.start_kernel = function() end
  vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://stub/~/" .. what))
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    local b = vim.api.nvim_get_current_buf()
    if vim.api.nvim_buf_get_name(b):find(what, 1, true) == nil then return false end
    if what:find("ipynb", 1, true) then return H.NB.get(b) ~= nil and vim.b[b].jupynvim_filetype ~= nil end
    return vim.api.nvim_buf_line_count(b) > 1
  end, 30000)
  buf = vim.api.nvim_get_current_buf()
  H.J.start_kernel = start_kernel
  H.wait(function() return false end, 400)
  return buf, rhome
end

-- ═══════════════════════════════════════════════════════════════════════════
-- W1: the events, for each command
-- ═══════════════════════════════════════════════════════════════════════════
local W1_CMDS = {
  { "write", "write" }, { "update", "update" }, { "wall", "wall" }, { "wqa", "wqall" },
  { "x", "xit" }, { "wq", "wq" }, { "xall", "xall" },
}
for _, c in ipairs(W1_CMDS) do
  case("W1 :" .. c[1], {
    run = function(H)
      local path = H.nb()
      local buf = H.open(path)
      H.set("path", path)
      H.set("buf", buf)
      H.CM.enter_edit(buf)
      H.hook_edit_c1(buf)
      H.record(path, buf)
      -- the buffer is modified, as :update and :wall need
      local r = H.cell_rows(buf).c3.start
      vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3  " })
      vim.cmd(c[2])
    end,
    verify = function(R, V)
      V.events_once("W1 :" .. c[1], R)
    end,
  })
end

case("W1 :w in cell command mode", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.set("buf", buf)
    H.record(path, buf)
    H.set("mode_before", H.CM.mode(buf))
    vim.cmd("write")
    H.set("mode_after", H.CM.mode(buf))
  end,
  verify = function(R, V)
    local ev = V.events_of(R)
    V.chk("W1 command mode: the notebook is in cell command mode before and after :w",
          R.set.mode_before == "command" and R.set.mode_after == "command", V.dump({ R.set.mode_before, R.set.mode_after }))
    V.chk("W1 command mode: BufWritePre then BufWritePost, once each",
          #ev == 2 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost", V.dump(V.names(ev)))
    V.chk("W1 command mode: no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W2: a failed save fires BufWritePre only
-- ═══════════════════════════════════════════════════════════════════════════
case("W2 the backend refuses the save", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.CM.enter_edit(buf)
    H.record(path, buf)
    local nb = H.NB.get(buf)
    local cl = H.J._nb_client(nb)
    local call_sync = cl.call_sync
    cl.call_sync = function(self, method, params, ...)
      if method == "save" then return "disk full" end
      return call_sync(self, method, params, ...)
    end
    local r = H.cell_rows(buf).c1.start
    vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "x=1  # edited" })
    H.set("ok", pcall(vim.cmd, "write"))
    H.wait(function() return false end, 300)
    H.set("modified", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local ev = V.events_of(R)
    V.chk("W2 backend: BufWritePre fired once and BufWritePost not at all",
          #ev == 1 and ev[1].event == "BufWritePre", V.dump(V.names(ev)))
    V.chk("W2 backend: the save failed (the buffer is still modified) and said so at ERROR",
          R.set.modified == true and #V.level_notes(R, vim.log.levels.ERROR) >= 1, V.dump(R.notes))
    V.chk("W2 backend: the file on disk is as it was", V.disk(R.set.path).c1 == "x=1\ny=2", V.dump(V.disk(R.set.path)))
  end,
})

case("W2 the file on disk was unread", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.record(path, buf)
    H.NB.get(buf).unread_file = true
    H.set("ok", pcall(vim.cmd, "write"))
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local ev = V.events_of(R)
    V.chk("W2 unread: BufWritePre fired once and BufWritePost not at all",
          #ev == 1 and ev[1].event == "BufWritePre", V.dump(V.names(ev)))
    V.chk("W2 unread: the write was refused at ERROR", #V.level_notes(R, vim.log.levels.ERROR) >= 1, V.dump(R.notes))
  end,
})

-- a failed write stops the rest of a typed :wa (the write chain, tests/spec/restart/write_chain_spec.lua): the
-- notebooks that come after the failing one are written, the line stops after the last, and each notebook fires its
-- own events (BufWritePost included, for the ones that were written)
case("W2 :wa with a failing notebook first and a live one last", {
  run = function(H)
    local pa, pb = H.nb(nil, "a"), H.nb(nil, "b")
    local a = H.open(pa)
    local b = H.open(pb)
    H.set("pa", pa)
    H.set("pb", pb)
    H.set("a", a)
    H.set("b", b)
    H.record(nil, nil)
    for _, buf in ipairs({ a, b }) do
      vim.cmd("buffer " .. buf)
      H.CM.enter_edit(buf)
      local r = H.cell_rows(buf).c1.start
      vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "x=1  # edited" })
    end
    local nb_a = H.NB.get(a)
    local cl = H.J._nb_client(nb_a)
    local call_sync = cl.call_sync
    cl.call_sync = function(self, method, params, ...)
      if method == "save" and params.session_id == nb_a.session_id then return "disk full" end
      return call_sync(self, method, params, ...)
    end
    _G.save_spec_after = nil
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(":wa | lua _G.save_spec_after = 1<CR>", true, false, true), "tx", false)
    H.set("rest_ran", _G.save_spec_after == 1)
    -- a typed line that was stopped leaves the interrupt set: the loop takes it before it waits, so the script does
    -- (write_chain_spec says the same)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "tx", false)
    vim.wait(1)
    H.wait(function() return false end, 500)
    H.set("a_modified", vim.bo[a].modified)
    H.set("b_modified", vim.bo[b].modified)
  end,
  verify = function(R, V)
    local names = {}
    for _, e in ipairs(R.events) do names[#names + 1] = e.event .. ":" .. (e.abuf == R.set.a and "a" or e.abuf == R.set.b and "b" or "?") end
    V.chk("W2 :wa chain: the failing notebook fired BufWritePre only, the live one both (A Pre, B Pre, B Post)",
          V.dump(names) == V.dump({ "BufWritePre:a", "BufWritePre:b", "BufWritePost:b" }), V.dump(names))
    V.chk("W2 :wa chain: the live notebook was written and the failing one was not",
          V.disk(R.set.pb).c1 == "x=1  # edited\ny=2" and V.disk(R.set.pa).c1 == "x=1\ny=2"
          and R.set.a_modified == true and R.set.b_modified == false, V.dump({ V.disk(R.set.pb), V.disk(R.set.pa) }))
    V.chk("W2 :wa chain: the rest of the typed line did not run (the failed write stops it)", R.set.rest_ran == false, V.dump(R.set.rest_ran))
    local errors = V.level_notes(R, vim.log.levels.ERROR)
    V.chk("W2 :wa chain: one ERROR, the save that failed (no error of a hook)",
          #errors == 1 and not errors[1][1]:find("BufWrite", 1, true), V.dump(R.notes))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W3: Neovim's save hooks for a language server
-- ═══════════════════════════════════════════════════════════════════════════
case("W3 text mode", {
  run = function(H)
    local name = H.fake("text", { "--save" })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.client(buf, name)
    H.record(path, buf)
    H.set("rows_before", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local log = R.set.fake_log
    local ev = V.events_of(R)
    V.chk("W3 text: the events fired once each", #ev == 2, V.dump(V.names(ev)))
    V.chk("W3 text: textDocument/willSave sent once", V.count(log, "textDocument/willSave") == 1)
    V.chk("W3 text: textDocument/willSaveWaitUntil asked once", V.count(log, "textDocument/willSaveWaitUntil") == 1)
    local d = V.disk(R.set.path)
    V.chk("W3 text: the server's whole-document edit reached the code rows only (c1 has `# saved`, c3 and the markdown cell as they were)",
          d.c1 == "# saved\nx=1\ny=2" and d.m2 == "# notes" and d.c3 == "z=3\nprint(z)", V.dump(d))
    local saves = V.received(log, "textDocument/didSave")
    V.chk("W3 text: textDocument/didSave sent once", #saves == 1, #saves)
    V.chk("W3 text: its text is the code view of the saved notebook",
          saves[1] and ev[2] and saves[1].params.text == ev[2].code_view and ev[2].code_view:sub(1, 16) == "# saved\nx=1\ny=2\n"
          and ev[2].code_view:sub(-13) == "z=3\nprint(z)\n" and not ev[2].code_view:find("notes", 1, true),
          V.dump({ saves[1] and saves[1].params.text, ev[2] and ev[2].code_view }))
    V.chk("W3 text: the order is willSave, willSaveWaitUntil, then didSave",
          V.order(log, { "textDocument/willSave", "textDocument/willSaveWaitUntil", "textDocument/didSave" }))
  end,
})

case("W3 notebook mode", {
  run = function(H)
    local name = H.fake("notebook", { "--save" })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.client(buf, name)
    H.record(path, buf)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local log = R.set.fake_log
    local ev = V.events_of(R)
    V.chk("W3 notebook: the events fired once each", #ev == 2, V.dump(V.names(ev)))
    V.chk("W3 notebook: notebookDocument/didSave sent once", V.count(log, "notebookDocument/didSave") == 1,
          V.count(log, "notebookDocument/didSave"))
    V.chk("W3 notebook: no textDocument/didSave and no willSaveWaitUntil for a server that holds cells",
          V.count(log, "textDocument/didSave") == 0 and V.count(log, "textDocument/willSaveWaitUntil") == 0)
    local d = V.disk(R.set.path)
    V.chk("W3 notebook: the file is as it was", d.c1 == "x=1\ny=2" and d.m2 == "# notes" and d.c3 == "z=3\nprint(z)", V.dump(d))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W4: a user BufWritePre autocmd that calls vim.lsp.buf.format()
-- ═══════════════════════════════════════════════════════════════════════════
local function format_hook(H, buf, call)
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = vim.api.nvim_create_augroup("save_spec_format", { clear = true }),
    pattern = "*",
    callback = function(a)
      if a.buf ~= buf then return end
      call(buf)
    end,
  })
end

for _, mode in ipairs({ "text", "notebook" }) do
  for _, how in ipairs({ "command", "edit" }) do
    case(("W4 format() [%s mode, %s]"):format(mode, how), {
      run = function(H)
        local name = H.fake(mode)
        local path = H.nb()
        local buf = H.open(path)
        H.set("path", path)
        H.client(buf, name)
        if how == "edit" then H.CM.enter_edit(buf) end
        H.record(path, buf)
        format_hook(H, buf, function(b) vim.lsp.buf.format({ bufnr = b, timeout_ms = 4000 }) end)
        vim.cmd("write")
        H.wait(function() return false end, 300)
        H.set("mode_after", H.CM.mode(buf))
        H.set("cells", H.cell_rows(buf))
      end,
      verify = function(R, V)
        local P = ("W4 format() [%s mode, %s] "):format(mode, how)
        local log = R.set.fake_log
        local d = V.disk(R.set.path)
        V.chk(P .. "the notebook is in " .. how .. " mode afterwards", R.set.mode_after == how, R.set.mode_after)
        V.chk(P .. "the markdown cell is as it was", d.m2 == "# notes", V.dump(d))
        if mode == "text" then
          V.chk(P .. "one textDocument/formatting request", V.count(log, "textDocument/formatting") == 1)
          V.chk(P .. "the server's edit is in c1 and the file; c3 is as it was",
                d.c1 == "# formatted\nx=1\ny=2" and d.c3 == "z=3\nprint(z)", V.dump(d))
        else
          local reqs = V.received(log, "textDocument/formatting")
          local uris = {}
          for _, q in ipairs(reqs) do uris[#uris + 1] = q.params.textDocument.uri end
          V.chk(P .. "one textDocument/formatting request for each code cell, never for the notebook",
                #reqs == 2 and uris[1]:find("#", 1, true) and uris[2]:find("#", 1, true) and uris[1] ~= uris[2]
                and uris[1]:sub(1, 22) == "vscode-notebook-cell:/" , V.dump(uris))
          V.chk(P .. "each cell's edit is on its own rows: `# formatted` above the first row of c1 and of c3",
                d.c1 == "# formatted\nx=1\ny=2" and d.c3 == "# formatted\nz=3\nprint(z)", V.dump(d))
        end
        V.chk(P .. "no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
      end,
    })
  end
end

case("W4 rangeFormatting [notebook mode]", {
  run = function(H)
    local name = H.fake("notebook")
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.client(buf, name)
    H.record(path, buf)
    local R = H.cell_rows(buf)
    -- from the second row of c1 to the first row of c3 (the markdown cell between them is no code)
    local s, e = { R.c1.start + 2, 0 }, { R.c3.start + 1, 3 }
    format_hook(H, buf, function(b) vim.lsp.buf.format({ bufnr = b, timeout_ms = 4000, range = { start = s, ["end"] = e } }) end)
    vim.cmd("write")
    H.wait(function() return false end, 300)
    H.set("cells", R)
  end,
  verify = function(R, V)
    local P = "W4 rangeFormatting [notebook mode] "
    local log = R.set.fake_log
    local reqs = V.received(log, "textDocument/rangeFormatting")
    V.chk(P .. "one request for each code cell the range meets (c1 and c3), the markdown cell between them is asked nothing",
          #reqs == 2, #reqs)
    local r1 = reqs[1] and reqs[1].params.range
    local r2 = reqs[2] and reqs[2].params.range
    -- (Neovim makes the end of a range given as rows and columns one column further)
    V.chk(P .. "the range is cut to the cell: c1 from its second row to its end, c3 from its first row to column 4",
          r1 and r1.start.line == 1 and r1.start.character == 0 and r1["end"].line == 1
          and r2 and r2.start.line == 0 and r2["end"].line == 0 and r2["end"].character == 4, V.dump({ r1, r2 }))
    local d = V.disk(R.set.path)
    V.chk(P .. "each edit is on the rows of its cell (`# formatted` at the start of each range)",
          d.c1 == "x=1\n# formatted\ny=2" and d.c3 == "# formatted\nz=3\nprint(z)" and d.m2 == "# notes", V.dump(d))
  end,
})

case("W4 rangesFormatting [notebook mode]", {
  run = function(H)
    local name = H.fake("notebook", nil, { documentRangeFormattingProvider = { rangesSupport = true } })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.client(buf, name)
    H.record(path, buf)
    local R = H.cell_rows(buf)
    -- (the rows of a range given to vim.lsp.buf.format are 1-based)
    local ranges = {
      { start = { R.c1.start + 1, 0 }, ["end"] = { R.c1.start + 1, 3 } },
      { start = { R.c1.start + 2, 0 }, ["end"] = { R.c1.start + 2, 3 } },
      { start = { R.c3.start + 2, 0 }, ["end"] = { R.c3.start + 2, 8 } },
    }
    format_hook(H, buf, function(b) vim.lsp.buf.format({ bufnr = b, timeout_ms = 4000, range = ranges }) end)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local P = "W4 rangesFormatting [notebook mode] "
    local log = R.set.fake_log
    local reqs = V.received(log, "textDocument/rangesFormatting")
    V.chk(P .. "one request for each code cell that has a range (c1 with two, c3 with one)",
          #reqs == 2 and #reqs[1].params.ranges == 2 and #reqs[2].params.ranges == 1, V.dump(reqs))
    local d = V.disk(R.set.path)
    V.chk(P .. "each range's edit is on its cell's rows",
          d.c1 == "# formatted\nx=1\n# formatted\ny=2", V.dump(d))
    V.chk(P .. "c3 has its edit above its second row, the markdown cell is as it was",
          d.c3 == "z=3\n# formatted\nprint(z)" and d.m2 == "# notes", V.dump(d))
  end,
})

case("W4 a server that does not format is not asked [notebook mode]", {
  run = function(H)
    local name = H.fake("notebook", nil, { documentFormattingProvider = false })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    local c = H.client(buf, name)
    local res = c:request_sync("textDocument/formatting",
      { textDocument = { uri = vim.uri_from_bufnr(buf) }, options = { tabSize = 4, insertSpaces = true } }, 3000, buf)
    H.set("result", res and res.result == nil)
  end,
  verify = function(R, V)
    V.chk("W4 unsupported: nothing came back and the server got no formatting request",
          R.set.result == true and V.count(R.set.fake_log, "textDocument/formatting") == 0, V.dump(R.set))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W5: conform driven LazyVim's way
-- ═══════════════════════════════════════════════════════════════════════════
local function lazyvim_hook(buf, extra)
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = vim.api.nvim_create_augroup("save_spec_lazyformat", { clear = true }),
    pattern = "*",
    callback = function(a)
      if a.buf ~= buf then return end
      require("conform").format(vim.tbl_extend("force", { bufnr = a.buf, timeout_ms = 3000, async = false, quiet = false,
                                                          lsp_format = "fallback" }, extra or {}))
    end,
  })
end

for _, how in ipairs({ "command", "edit" }) do
  case("W5 conform, LazyVim's way [" .. how .. " mode]", {
    run = function(H)
      H.conform({ formatters_by_ft = { python = { "fakefmt" } } })
      local path = H.nb()
      local buf = H.open(path)
      H.set("path", path)
      if how == "edit" then H.CM.enter_edit(buf) end
      lazyvim_hook(buf)
      vim.cmd("write")
      H.wait(function() return false end, 300)
      H.set("rows", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      H.set("modified", vim.bo[buf].modified)
      H.set("mode_after", H.CM.mode(buf))
    end,
    verify = function(R, V)
      local P = "W5 conform [" .. how .. " mode] "
      local d = V.disk(R.set.path)
      V.chk(P .. "the code cells are formatted in the buffer and in the file, the markdown cell is as it was",
            d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes", V.dump(d))
      V.chk(P .. "no error and no warning said (fakefmt errors on any separator row: none was given to it)",
            #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
      V.chk(P .. "the save worked (the buffer is not modified) and the mode is " .. how,
            R.set.modified == false and R.set.mode_after == how, V.dump({ R.set.modified, R.set.mode_after }))
    end,
  })
end

-- W5c: conform's formatters are told the file of the kernel's language next to the notebook (`<notebook>.ipynb.py`,
-- in the notebook's folder), as for a .py file there, wherever Neovim was started: conform itself gives a buffer with a
-- 'buftype' (a notebook's is acwrite) `<cwd>/unnamed_temp.py` and the working folder (the stand-in's conform.runner
-- does as conform 016802d does), so a formatter would read the configuration of the working folder. Every context a
-- formatter gets: its availability check (condition), its run reading stdin, its run reading a temporary file
-- (stdin = false, `.conform.<n>.<file>` next to the file); on :w (LazyVim's way) and by hand.
for _, how in ipairs({ "save", "hand" }) do
  case("W5c conform's formatters are told the file next to the notebook, Neovim started elsewhere [" .. how .. "]", {
    run = function(H)
      local seen = {}
      H.set("seen", seen)
      local function rec(kind)
        return function(_, ctx, lines, callback)
          seen[#seen + 1] = { kind = kind, filename = ctx.filename, dirname = ctx.dirname, buf = ctx.buf }
          local out = {}
          for i, line in ipairs(lines) do
            local n, v = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
            out[i] = n and (n .. " = " .. v) or line
          end
          callback(nil, out)
        end
      end
      H.conform({
        formatters_by_ft = { python = { "ctxrec", "ctxtmp" } },
        formatters = {
          ctxrec = { format = rec("stdin"), condition = function(_, ctx)
            seen[#seen + 1] = { kind = "condition", filename = ctx.filename, dirname = ctx.dirname }
            return true
          end },
          ctxtmp = { format = rec("tmpfile"), stdin = false },
        },
      })
      vim.fn.mkdir(H.dir .. "/proj", "p")
      vim.fn.mkdir(H.dir .. "/elsewhere", "p")
      local path = H.nb(nil, "proj/nb")
      vim.cmd.cd(vim.fn.fnameescape(H.dir .. "/elsewhere"))
      local buf = H.open(path)
      H.set("path", vim.api.nvim_buf_get_name(buf))
      H.set("cwd", vim.fn.getcwd())
      H.set("buf", buf)
      if how == "save" then
        lazyvim_hook(buf)
        vim.cmd("write")
        H.wait(function() return false end, 300)
      else
        H.set("done", require("conform").format({ bufnr = buf, timeout_ms = 3000, lsp_format = "never" }))
      end
      H.set("rows", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    end,
    verify = function(R, V)
      local P = "W5c [" .. how .. "] "
      local path = tostring(R.set.path)
      local file, folder = path .. ".py", vim.fs.dirname(path)
      local seen = R.set.seen or {}
      local kinds = {}
      for _, s in ipairs(seen) do kinds[s.kind] = (kinds[s.kind] or 0) + 1 end
      V.chk(P .. "the availability check and both formatters ran (precondition)", (kinds.condition or 0) >= 1
            and (kinds.stdin or 0) >= 1 and (kinds.tmpfile or 0) >= 1 and R.set.cwd ~= folder, V.dump({ kinds, R.set.cwd }))
      local ok_dir, ok_file, ok_tmp, ok_buf = true, true, true, true
      for _, s in ipairs(seen) do
        if s.dirname ~= folder then ok_dir = false end
        if s.kind == "tmpfile" then
          if not (vim.fs.dirname(s.filename) == folder and vim.fs.basename(s.filename):match("^%.conform%.%d+%.nb%.ipynb%.py$")) then
            ok_tmp = false
          end
        elseif s.filename ~= file then
          ok_file = false
        end
        if s.kind ~= "condition" and s.buf ~= R.set.buf then ok_buf = false end
      end
      V.chk(P .. "every context's folder is the notebook's, " .. folder .. ", not the working folder", ok_dir, V.dump(seen))
      V.chk(P .. "the file is " .. file .. " (the check and the run that reads stdin)", ok_file, V.dump(seen))
      V.chk(P .. "a formatter that reads a file gets .conform.<n>.nb.ipynb.py in the notebook's folder", ok_tmp, V.dump(seen))
      V.chk(P .. "the context's buffer is the notebook's", ok_buf, V.dump(seen))
      local d = how == "save" and V.disk(R.set.path) or nil
      V.chk(P .. "the code cells are formatted, the markdown cell is as it was", how == "hand"
            and vim.tbl_contains(R.set.rows or {}, "x = 1") and vim.tbl_contains(R.set.rows or {}, "# notes")
            or (d and d.c1 == "x = 1\ny = 2" and d.m2 == "# notes"), V.dump({ d, R.set.rows }))
    end,
  })
end

-- W5d (code review of 2026-11-27, round 2): the extension of W5c's file is the one the notebook's
-- language_info.file_extension names, a value of the notebook file, and it goes into the names of files and documents
-- next to the notebook: the file conform's formatters are told they format and the temporary file of one that reads a
-- file (stdin = false), the scratch of formatter.nvim, neoformat and ALE (HK.scratch_new), a text-mode server's format
-- document (lsp/textformat.lua). A value holding a path ("./../../outside/x.pth") put them in another folder: the
-- pinned conform then made folders on the way, wrote the notebook's code there and removed empty folders it had
-- made (save_plugins_spec P10). Such a value is not taken, the language's own extension is; a plain extension the
-- metadata names (an R kernel's ".r") still is. Neovim is started elsewhere, the notebook is saved LazyVim's way, and
-- (Python) a text-mode fake server formats it by hand.
local W5D = {
  { label = "a path that climbs out of the notebook's folder", fe = "./../../outside/x.pth", want = ".py" },
  { label = "a plain extension followed by a path", fe = ".py/../../outside/x", want = ".py" },
  { label = "an R kernel's plain .r (the control: still taken)", fe = ".r", want = ".r", r = true },
}
for _, w in ipairs(W5D) do
  case("W5d the file extension a notebook's metadata names, " .. w.label, {
    run = function(H)
      local seen = {}
      H.set("seen", seen)
      local function rec(kind)
        return function(_, ctx, lines, callback)
          seen[#seen + 1] = { kind = kind, filename = ctx.filename, dirname = ctx.dirname, buf = ctx.buf }
          local out = {}
          for i, line in ipairs(lines) do
            local n, v = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
            out[i] = n and (n .. " = " .. v) or line
          end
          callback(nil, out)
        end
      end
      H.conform({
        formatters_by_ft = { [w.r and "r" or "python"] = { "ctxrec", "ctxtmp" } },
        formatters = {
          ctxrec = { format = rec("stdin"), condition = function(_, ctx)
            seen[#seen + 1] = { kind = "condition", filename = ctx.filename, dirname = ctx.dirname }
            return true
          end },
          ctxtmp = { format = rec("tmpfile"), stdin = false },
        },
      })
      local name = (not w.r) and H.fake("text", { "--fmt-black" }) or nil
      for _, d in ipairs({ "proj", "elsewhere", "outside" }) do vim.fn.mkdir(H.dir .. "/" .. d, "p") end
      local meta = w.r and { kernelspec = { display_name = "R", language = "R", name = "ir" },
                             language_info = { name = "R", file_extension = w.fe } }
        or { kernelspec = { display_name = "python", language = "python", name = "python3" },
             language_info = { name = "python", file_extension = w.fe } }
      local path = H.nb(nil, "proj/nb", meta)
      vim.cmd.cd(vim.fn.fnameescape(H.dir .. "/elsewhere"))
      local buf = H.open(path)
      H.set("path", vim.api.nvim_buf_get_name(buf))
      H.set("cwd", vim.fn.getcwd())
      H.set("buf", buf)
      H.set("ft", vim.bo[buf].filetype)
      local HK = require("jupynvim.lsp.savehooks")
      H.set("ext", HK.extension(buf))
      local S = HK.scratch_new(buf)
      H.set("scratch", vim.api.nvim_buf_get_name(S))
      vim.api.nvim_buf_delete(S, { force = true })
      lazyvim_hook(buf)
      vim.cmd("write")
      H.wait(function() return false end, 300)
      H.set("modified", vim.bo[buf].modified)
      if name then
        H.set("attached", H.client(buf, name) ~= nil)
        vim.lsp.buf.format({ bufnr = buf, timeout_ms = 4000, name = name })
        H.wait(function() return false end, 300)
      end
    end,
    verify = function(R, V)
      local P = "W5d [" .. w.label .. "] "
      local path = tostring(R.set.path)
      local file, folder = path .. w.want, vim.fs.dirname(path)
      local seen = R.set.seen or {}
      local kinds = {}
      for _, s in ipairs(seen) do kinds[s.kind] = (kinds[s.kind] or 0) + 1 end
      V.chk(P .. "the notebook is a " .. (w.r and "R" or "Python") .. " one, the availability check and both formatters "
            .. "ran, Neovim is elsewhere (precondition)", R.set.ft == (w.r and "r" or "python") and (kinds.condition or 0) >= 1
            and (kinds.stdin or 0) >= 1 and (kinds.tmpfile or 0) >= 1 and R.set.cwd ~= folder,
            V.dump({ R.set.ft, kinds, R.set.cwd }))
      V.chk(P .. "the extension is " .. w.want, R.set.ext == w.want, tostring(R.set.ext))
      local ok_dir, ok_file, ok_tmp = true, true, true
      for _, s in ipairs(seen) do
        if s.dirname ~= folder then ok_dir = false end
        if s.kind == "tmpfile" then
          if not (vim.fs.dirname(s.filename) == folder
                  and vim.fs.basename(s.filename):match("^%.conform%.%d+%.nb%.ipynb" .. vim.pesc(w.want) .. "$")) then
            ok_tmp = false
          end
        elseif s.filename ~= file then
          ok_file = false
        end
      end
      V.chk(P .. "conform: every context's folder is the notebook's, " .. folder, ok_dir, V.dump(seen))
      V.chk(P .. "conform: the file is " .. file .. " (the check and the run that reads stdin)", ok_file, V.dump(seen))
      V.chk(P .. "conform: a formatter that reads a file gets .conform.<n>.nb.ipynb" .. w.want .. " in the notebook's folder",
            ok_tmp, V.dump(seen))
      V.chk(P .. "the scratch of formatter.nvim, neoformat and ALE is named " .. file, R.set.scratch == file,
            tostring(R.set.scratch))
      local d = V.disk(R.set.path)
      V.chk(P .. "saved, the code cells formatted, the markdown cell as it was, nothing said at WARN or ERROR",
            R.set.modified == false and d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes"
            and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ R.set.modified, d, R.notes }))
      if not w.r then
        local own = vim.uri_from_fname(path)
        local docs = {}
        for _, m in ipairs(V.received(R.set.fake_log, "textDocument/didOpen")) do
          local u = m.params.textDocument.uri
          if u ~= own then docs[#docs + 1] = u end
        end
        V.chk(P .. "the text-mode server's format document is " .. own .. ".jnvfmt-<n>" .. w.want .. ", and it was the only "
              .. "other document opened", R.set.attached == true and #docs == 1
              and docs[1]:sub(1, #own) == own and docs[1]:sub(#own + 1):find("^%.jnvfmt%-%d+" .. vim.pesc(w.want) .. "$") ~= nil,
              V.dump({ R.set.attached, own, docs }))
      end
    end,
  })
end

case("W5 conform loaded after the notebook opened (no lazy.nvim): wrapped at the save", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.conform({ formatters_by_ft = { python = { "fakefmt" } } })
    lazyvim_hook(buf)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local d = V.disk(R.set.path)
    V.chk("W5 late: the code is formatted, markdown intact, no error said",
          d.c1 == "x = 1\ny = 2" and d.m2 == "# notes" and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ d, R.notes }))
  end,
})

-- conform loaded before the notebook opened: its format is the notebook's already, with no save yet (a key bound to it)
case("W5 conform.format by hand on a notebook opened after conform was loaded", {
  run = function(H)
    H.conform({ formatters_by_ft = { python = { "fakefmt" } } })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.set("rows_before", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    H.set("done", require("conform").format({ bufnr = buf, timeout_ms = 3000, lsp_format = "fallback" }))
    H.set("rows", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    H.set("mode_after", H.CM.mode(buf))
  end,
  verify = function(R, V)
    local rows = R.set.rows or {}
    local want = vim.deepcopy(R.set.rows_before or {})
    for i, l in ipairs(want) do
      if l == "x=1" then want[i] = "x = 1" elseif l == "y=2" then want[i] = "y = 2" elseif l == "z=3" then want[i] = "z = 3" end
    end
    V.chk("W5 by hand: conform.format formatted the code rows of the notebook (the formatter ran on the code view, no separator was given to it)",
          R.set.done == true and V.dump(rows) == V.dump(want), V.dump({ rows, want }))
    V.chk("W5 by hand: no error said, the notebook is still in cell command mode", #V.level_notes(R, vim.log.levels.WARN) == 0
          and R.set.mode_after == "command", V.dump({ R.notes, R.set.mode_after }))
  end,
})

case("W5 conform loaded by lazy.nvim (the LazyLoad event)", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.conform({ formatters_by_ft = { python = { "fakefmt" } } })
    vim.api.nvim_exec_autocmds("User", { pattern = "LazyLoad", data = "conform.nvim", modeline = false })
    -- wrapped before any save
    H.set("wrapped", debug.getinfo(require("conform").format, "S").source:find("lsp/format.lua", 1, true) ~= nil)
    lazyvim_hook(buf)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local d = V.disk(R.set.path)
    V.chk("W5 LazyLoad: conform.format is wrapped as soon as lazy.nvim has loaded conform", R.set.wrapped == true)
    V.chk("W5 LazyLoad: the code is formatted, markdown intact, no error said",
          d.c1 == "x = 1\ny = 2" and d.m2 == "# notes" and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ d, R.notes }))
  end,
})

-- lsp_format: never, fallback (with and without a command-line formatter), prefer, first, last
local ORDERS = {
  -- { name, lsp_format, formatters, expects the command-line formatter, expects the language server }
  { "never", "never", { "fakefmt" }, true, false },
  { "fallback with a formatter", "fallback", { "fakefmt" }, true, false },
  { "fallback without a formatter", "fallback", {}, false, true },
  { "prefer", "prefer", { "fakefmt" }, false, true },
  { "first", "first", { "fakefmt" }, true, true },
  { "last", "last", { "fakefmt" }, true, true },
}
case("W5 conform lsp_format", {
  run = function(H)
    local conform = H.conform({ formatters_by_ft = { python = { "fakefmt" } } })
    local name = H.fake("notebook")
    H.set("variants", {})
    local order = {}
    vim.api.nvim_create_autocmd("LspRequest", {
      callback = function(a)
        local r = a.data and a.data.request
        if r and r.type == "pending" and r.method == "textDocument/formatting" then order[#order + 1] = "lsp" end
      end,
    })
    local fmt = conform.builtin.fakefmt
    local inner = fmt.format
    fmt.format = function(self, ctx, lines, cb) order[#order + 1] = "cli"; return inner(self, ctx, lines, cb) end
    for i, v in ipairs(ORDERS) do
      conform.formatters_by_ft.python = v[3]
      local path = H.nb(nil, "nb" .. i)
      local buf = H.open(path)
      H.client(buf, name)
      lazyvim_hook(buf, { lsp_format = v[2] })
      order = {}
      vim.cmd("write")
      H.wait(function() return false end, 300)
      local vs = H.set_values.variants
      vs[#vs + 1] = { name = v[1], path = path, order = vim.deepcopy(order) }
      vim.cmd("bwipeout! " .. buf)
    end
  end,
  verify = function(R, V)
    for i, v in ipairs(ORDERS) do
      local got = R.set.variants and R.set.variants[i]
      local P = "W5 lsp_format " .. v[1] .. ": "
      if not got then
        V.chk(P .. "ran", false)
      else
        local d = V.disk(got.path)
        local cli_ok = (d.c1:find("x = 1", 1, true) ~= nil) == v[4]
        local lsp_ok = (d.c1:find("# formatted", 1, true) ~= nil) == v[5]
        V.chk(P .. "the command-line formatter " .. (v[4] and "ran" or "did not run") .. " and the language server "
              .. (v[5] and "formatted" or "did not"), cli_ok and lsp_ok and d.m2 == "# notes", V.dump({ d, got.order }))
        if v[2] == "first" then
          V.chk(P .. "the language server first, then the command-line formatter", got.order[1] == "lsp" and got.order[#got.order] == "cli", V.dump(got.order))
        end
        if v[2] == "last" then
          V.chk(P .. "the command-line formatter first, then the language server", got.order[1] == "cli" and got.order[#got.order] == "lsp", V.dump(got.order))
        end
      end
    end
    V.chk("W5 lsp_format: no error or warning said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  end,
})

case("W5 conform with a language server that answers one whole-document edit (text mode, fallback)", {
  run = function(H)
    H.conform({ formatters_by_ft = { python = {} } })
    local name = H.fake("text", { "--whole-doc" })
    local path = H.nb(nil)
    local buf = H.open(path)
    H.set("path", path)
    H.client(buf, name)
    lazyvim_hook(buf)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local d = V.disk(R.set.path)
    V.chk("W5 whole-doc: the server's formatting is in the code cells and the markdown cell is as it was",
          d.c1 == "x = 1\ny = 2" and d.m2 == "# notes" and d.c3:find("z = 3", 1, true) ~= nil, V.dump(d))
  end,
})

case("W5 a formatter that fails: said once, the notebook is still saved", {
  run = function(H)
    H.conform({ formatters_by_ft = { python = { "failfmt", "fakefmt" } } })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    lazyvim_hook(buf)
    vim.cmd("write")
    H.wait(function() return false end, 400)
    H.set("modified", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local d = V.disk(R.set.path)
    local errors = V.level_notes(R, vim.log.levels.ERROR)
    V.chk("W5 failing formatter: conform's own message is said once (a formatter that fails is reported, as for a file)",
          #errors == 1 and errors[1][1] == "Formatter failed. See :ConformInfo for details", V.dump(R.notes))
    V.chk("W5 failing formatter: the notebook was saved as it was (nothing half formatted), markdown intact",
          R.set.modified == false and d.c1 == "x=1\ny=2" and d.m2 == "# notes" and d.c3 == "z=3\nprint(z)", V.dump({ d, R.set.modified }))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W6: conform's own format_on_save and format_after_save
-- ═══════════════════════════════════════════════════════════════════════════
case("W6 format_on_save", {
  run = function(H)
    H.conform({ formatters_by_ft = { python = { "fakefmt" } }, format_on_save = { timeout_ms = 2000, lsp_format = "fallback" } })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.record(path, buf)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local ev = V.events_of(R)
    local d = V.disk(R.set.path)
    V.chk("W6 format_on_save: the file was written formatted, once, markdown intact",
          d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes" and #ev == 2, V.dump({ d, V.names(ev) }))
    V.chk("W6 format_on_save: no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  end,
})

case("W6 format_on_save as a function", {
  run = function(H)
    H.conform({ formatters_by_ft = { python = { "fakefmt" } },
                format_on_save = function(bufnr) H.set("asked", bufnr); return { timeout_ms = 2000 }, function(err) H.set("cb_err", err or false) end end })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.set("buf", buf)
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end,
  verify = function(R, V)
    local d = V.disk(R.set.path)
    V.chk("W6 function form: called with the notebook's buffer, its callback called without an error, the code formatted",
          R.set.asked == R.set.buf and R.set.cb_err == false and d.c1 == "x = 1\ny = 2" and d.m2 == "# notes", V.dump({ R.set, d }))
  end,
})

case("W6 format_after_save", {
  run = function(H)
    H.conform({ formatters_by_ft = { python = { "fakefmt" } }, format_after_save = { lsp_format = "fallback" } })
    local path = H.nb()
    local buf = H.open(path)
    H.set("path", path)
    H.record(path, buf)
    vim.cmd("write")
    -- the formatter runs after the save, then the notebook is saved again
    H.wait(function()
      local d = H.disk(path)
      return d and d.c1 == "x = 1\ny = 2" and not vim.bo[buf].modified
    end, 6000)
    H.wait(function() return false end, 300)
    H.set("modified", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local ev = V.events_of(R)
    local d = V.disk(R.set.path)
    V.chk("W6 format_after_save: the file ends up formatted, markdown intact, the buffer saved",
          d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes" and R.set.modified == false, V.dump({ d, R.set.modified }))
    V.chk("W6 format_after_save: the save came first as it was (the first BufWritePost still saw the unformatted file), then one more write, each event once per write",
          #ev == 4 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost" and ev[2].disk.c1 == "x=1\ny=2"
          and ev[3].event == "BufWritePre" and ev[4].event == "BufWritePost", V.dump(V.names(ev)))
    V.chk("W6 format_after_save: no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  end,
})

case("W6 format_on_save for a jupynvim:// file", {
  run = function(H)
    H.conform({ formatters_by_ft = { text = { "fakefmt" } }, format_on_save = { timeout_ms = 2000 } })
    local buf, rhome = remote_child(H, "x.txt")
    H.set("rhome", rhome)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a=1", "b=2" })
    H.set("filetype", vim.bo[buf].filetype)
    vim.cmd("write")
    H.wait(function() return false end, 600)
    H.set("modified", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local f = io.open(R.set.rhome .. "/x.txt")
    local t = f and f:read("*a") or ""
    if f then f:close() end
    V.chk("W6 jupynvim:// file: conform's own format_on_save formatted it before it was written (the callback skips its buffer type)",
          t == "a = 1\nb = 2\n" and R.set.modified == false, V.dump({ t, R.set.filetype, R.set.modified, R.notes }))
  end,
})

case("W6 format_after_save, :x", {
  run = function(H)
    local path = H.nb()
    local buf
    -- The plugin's own VimLeavePre has stopped the backend by the time conform's waits for the formatter (the
    -- plugin's handler is the first one made), and a backend on its way out may answer the first request of a save
    -- and exit before the next. This autocmd, made before conform's, has the backend say so: the save the formatter's
    -- result makes meets "backend exited" (the editor's copy is written then).
    vim.api.nvim_create_autocmd("VimLeavePre", {
      callback = function()
        local nb = buf and H.NB.get(buf)
        local cl = nb and H.J._nb_client(nb)
        if not cl then return end
        local call_sync = cl.call_sync
        cl.call_sync = function(self, method, params, ...)
          if method == "save" then return "backend exited" end
          return call_sync(self, method, params, ...)
        end
      end,
    })
    local conform = H.conform({ formatters_by_ft = { python = { "fakefmt" } }, format_after_save = { lsp_format = "fallback" } })
    -- a formatter that takes its time: it finishes while Neovim waits for it as it exits, never before the quit
    local fmt = conform.builtin.fakefmt
    local inner = fmt.format
    fmt.format = function(self, ctx, lines, cb) vim.defer_fn(function() inner(self, ctx, lines, cb) end, 200) end
    buf = H.open(path)
    H.set("path", path)
    H.record(path, buf)
    -- :x writes a modified buffer only
    H.CM.enter_edit(buf)
    local r = H.cell_rows(buf).c3.start
    vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3" })
    vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3 " })
    vim.cmd("xit")
  end,
  verify = function(R, V)
    local d = V.disk(R.set.path)
    V.chk("W6 :x with format_after_save: Neovim waited for the formatter and the file holds the formatted code",
          d and d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3 \nprint(z)" and d.m2 == "# notes", V.dump(d))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W7: a hook that errors
-- ═══════════════════════════════════════════════════════════════════════════
-- (a local notebook, and a notebook on a remote, whose events run with its address as their name)
local W78 = { { "BufWritePre", false }, { "BufWritePre", true }, { "BufWritePost", false }, { "BufWritePost", true } }
local function open_where(H, remote)
  if remote then
    local buf, rhome = remote_child(H, "R.ipynb")
    return buf, rhome .. "/R.ipynb"
  end
  local path = H.nb()
  return H.open(path), path
end

for _, w in ipairs(W78) do
  local ev, remote = w[1], w[2]
  local where = remote and " (a notebook on a remote)" or ""
  case("W7 a " .. ev .. " hook that errors" .. where, {
    run = function(H)
      local buf, path = open_where(H, remote)
      H.set("path", path)
      H.CM.enter_edit(buf)
      H.record(path, buf)
      vim.api.nvim_create_autocmd(ev, {
        group = vim.api.nvim_create_augroup("save_spec_boom", { clear = true }), pattern = "*",
        callback = function() error("hook went wrong") end,
      })
      local r = H.cell_rows(buf).c1.start
      vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "x=1  # edited" })
      H.set("ok", pcall(vim.cmd, "write"))
      H.wait(function() return false end, 400)
      H.set("modified", vim.bo[buf].modified)
    end,
    verify = function(R, V)
      local P = "W7 " .. ev .. " hook error" .. where .. ": "
      local errors = V.level_notes(R, vim.log.levels.ERROR)
      V.chk(P .. ":w did not raise and the file is saved with the edit",
            R.set.ok == true and V.disk(R.set.path).c1 == "x=1  # edited\ny=2" and R.set.modified == false, V.dump({ R.set.ok, V.disk(R.set.path) }))
      V.chk(P .. "exactly one ERROR is said, naming the event and the error",
            #errors == 1 and errors[1][1]:find("^jupynvim: " .. ev .. ": ") ~= nil and errors[1][1]:find("hook went wrong", 1, true) ~= nil,
            V.dump(R.notes))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- W8: a hook that writes the buffer again
-- ═══════════════════════════════════════════════════════════════════════════
for _, w in ipairs(W78) do
  local ev, remote = w[1], w[2]
  local where = remote and " (a notebook on a remote)" or ""
  case("W8 a " .. ev .. " hook that writes again" .. where, {
    run = function(H)
      local buf, path = open_where(H, remote)
      H.set("path", path)
      H.CM.enter_edit(buf)
      H.record(path, buf)
      local n = 0
      -- (nested: Neovim lets a hook start the BufWriteCmd of an acwrite buffer only then, as for any event)
      vim.api.nvim_create_autocmd(ev, {
        group = vim.api.nvim_create_augroup("save_spec_again", { clear = true }), pattern = "*", nested = true,
        callback = function(a)
          if a.buf ~= buf then return end
          n = n + 1
          local r = H.cell_rows(buf).c1.start
          vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "x=1  # " .. ev })
          vim.cmd("write")
        end,
      })
      vim.cmd("write")
      H.wait(function() return false end, 400)
      H.set("hook_calls", n)
      H.set("modified", vim.bo[buf].modified)
    end,
    verify = function(R, V)
      local P = "W8 " .. ev .. " writes again" .. where .. ": "
      local evs = V.events_of(R)
      V.chk(P .. "the hook ran once (the write it started fired nothing) and each event fired once",
            R.set.hook_calls == 1 and #evs == 2 and evs[1].event == "BufWritePre" and evs[2].event == "BufWritePost", V.dump({ R.set.hook_calls, V.names(evs) }))
      V.chk(P .. "the file holds the final text and the buffer is saved",
            V.disk(R.set.path).c1 == "x=1  # " .. ev .. "\ny=2" and R.set.modified == false, V.dump({ V.disk(R.set.path), R.set.modified }))
      V.chk(P .. "no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- W9: a remote notebook and a jupynvim:// file
-- ═══════════════════════════════════════════════════════════════════════════
-- (the same seven commands as W1, for a notebook on a remote and for a jupynvim:// file)
for _, c in ipairs(W1_CMDS) do
  case("W9 a notebook on a remote :" .. c[1], {
    run = function(H)
      local buf, rhome = remote_child(H, "R.ipynb")
      H.set("is_notebook", H.NB.get(buf) ~= nil)
      H.set("alias", H.NB.get(buf) and H.NB.get(buf).alias)
      H.set("name", vim.api.nvim_buf_get_name(buf))
      H.set("nbpath", H.NB.get(buf) and H.NB.get(buf).path)
      H.set("rpath", rhome .. "/R.ipynb")
      H.set("buf", buf)
      H.record(rhome .. "/R.ipynb", buf)
      H.CM.enter_edit(buf)
      H.hook_edit_c1(buf)
      local r = H.cell_rows(buf).c3.start
      vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3  " })
      vim.cmd(c[2])
      H.wait(function() return false end, 600)
    end,
    verify = function(R, V)
      local P = "W9 remote notebook :" .. c[1] .. ": "
      local ev = V.events_of(R)
      V.chk(P .. "it is a notebook on the remote", R.set.is_notebook == true and R.set.alias == "stub", V.dump(R.set))
      -- (its buffer is named by its path on the remote, which a hook would read as a path of this machine;
      -- its address is jupynvim://<alias> and the path the remote opened, as a remote file's name is)
      local url = "jupynvim://stub" .. tostring(R.set.nbpath)
      local function named(e) return e and e.afile == url and e.amatch == url and e.match == url and e.file == url end
      local real = vim.uv.fs_realpath(R.set.rpath)
      V.chk(P .. "the address names the notebook's file on the remote",
            real ~= nil and vim.uv.fs_realpath(url:sub(#"jupynvim://stub" + 1)) == real, V.dump({ url, real }))
      V.chk(P .. "BufWritePre then BufWritePost, once each, <afile>, <amatch> and the event's match and file its address " .. url,
            #ev == 2 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost" and named(ev[1]) and named(ev[2]),
            V.dump({ V.names(ev), ev[1] and { ev[1].afile, ev[1].amatch, ev[1].match, ev[1].file }, R.set.name }))
      V.chk(P .. "the events ran with the notebook's buffer", ev[1] and ev[1].abuf == R.set.buf
            and ev[2] and ev[2].abuf == R.set.buf, V.dump({ ev[1] and ev[1].abuf, ev[2] and ev[2].abuf, R.set.buf }))
      V.chk(P .. "the remote file was not written when BufWritePre ran, and had the hook's edit (made in BufWritePre, before the buffer was read) when BufWritePost ran",
            ev[1] and ev[1].disk and ev[1].disk.c1 == "x=1\ny=2" and ev[2] and ev[2].disk and ev[2].disk.c1 == "x=1  # hook\ny=2"
            and ev[2].disk.m2 == "# notes" and ev[2].disk.c3 == "z=3  \nprint(z)", V.dump({ ev[1] and ev[1].disk, ev[2] and ev[2].disk }))
      V.chk(P .. "no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
    end,
  })
end

for _, c in ipairs(W1_CMDS) do
  case("W9 a jupynvim:// file :" .. c[1], {
    run = function(H)
      local buf, rhome = remote_child(H, "x.txt")
      H.set("name", vim.api.nvim_buf_get_name(buf))
      H.set("rhome", rhome)
      H.record(nil, buf, function()
        local f = io.open(rhome .. "/x.txt")
        local t = f and f:read("*a") or ""
        if f then f:close() end
        return t
      end)
      vim.api.nvim_create_autocmd("BufWritePre", {
        group = vim.api.nvim_create_augroup("save_spec_txt_hook", { clear = true }), pattern = "*",
        callback = function(a)
          if a.buf == buf then vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "one (hook)" }) end
        end,
      })
      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "two!" })
      vim.cmd(c[2])
      H.wait(function() return false end, 600)
    end,
    verify = function(R, V)
      local P = "W9 jupynvim:// file :" .. c[1] .. ": "
      local ev = V.events_of(R)
      V.chk(P .. "BufWritePre then BufWritePost, once each, <afile> its name",
            #ev == 2 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost" and ev[1].afile == R.set.name
            and ev[2].afile == R.set.name, V.dump({ V.names(ev), R.set.name }))
      V.chk(P .. "the file on the remote was not written when BufWritePre ran, and held the hook's edit when BufWritePost ran",
            ev[1] and ev[1].disk == "one\ntwo\n" and ev[2] and ev[2].disk == "one (hook)\ntwo!\n", V.dump({ ev[1] and ev[1].disk, ev[2] and ev[2].disk }))
      V.chk(P .. "no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
    end,
  })
end

-- LazyVim's auto_create_dir (lazyvim/config/autocmds.lua): a hook that makes the folder of the
-- file it is given on save, and leaves alone a name of another machine (one with a scheme). The
-- remote of these cases is this machine, so a path on it is read as a real remote's path reads
-- here: moved under a file of the case's folder, where no folder can be made (as /home/ubuntu or
-- /jet/home of a real remote cannot be made on macOS).
local W9_DIR_TARGETS = {
  { "a notebook on a remote", "R.ipynb", url = true },
  { "a jupynvim:// file", "x.txt", url = true },
  { "a local notebook" },
}
for _, t in ipairs(W9_DIR_TARGETS) do
  case("W9 LazyVim's auto_create_dir on " .. t[1], {
    run = function(H)
      local buf, rhome
      if t[2] then
        buf, rhome = remote_child(H, t[2])
        H.set("path", rhome .. "/" .. t[2])
      else
        local path = H.nb()
        buf = H.open(path)
        H.set("path", path)
        rhome = H.dir
      end
      H.set("name", vim.api.nvim_buf_get_name(buf))
      H.set("is_notebook", H.NB.get(buf) ~= nil)
      H.set("nbpath", H.NB.get(buf) and H.NB.get(buf).path)
      local blocker = H.dir .. "/not-a-folder"
      local f = assert(io.open(blocker, "w"))
      f:write("a file\n")
      f:close()
      local roots = { vim.uv.fs_realpath(rhome) or rhome, rhome }
      local function as_here(p)
        if not t[2] then return p end
        for _, root in ipairs(roots) do
          if p:sub(1, #root + 1) == root .. "/" then return blocker .. "/home/ubuntu" .. p:sub(#root + 1) end
        end
        return p
      end
      local seen = {}
      H.set("seen", seen)
      vim.api.nvim_create_autocmd({ "BufWritePre" }, {
        group = vim.api.nvim_create_augroup("lazyvim_auto_create_dir", { clear = true }),
        callback = function(event)
          seen[#seen + 1] = { match = event.match, buf = event.buf }
          -- LazyVim's own lines, the path read as on this machine (as_here)
          if event.match:match("^%w%w+:[\\/][\\/]") then
            seen[#seen].skipped = true
            return
          end
          local file = vim.uv.fs_realpath(as_here(event.match)) or as_here(event.match)
          vim.fn.mkdir(vim.fn.fnamemodify(file, ":p:h"), "p")
        end,
      })
      if H.NB.get(buf) then
        H.CM.enter_edit(buf)
        local r = H.cell_rows(buf).c3.start
        vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3  " })
      else
        vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "two!" })
      end
      H.set("buf", buf)
      vim.cmd("write")
      H.wait(function() return false end, 600)
      H.set("modified", vim.bo[buf].modified)
      H.set("blocker_kept", vim.fn.filereadable(blocker) == 1 and vim.fn.isdirectory(blocker) == 0)
    end,
    verify = function(R, V)
      local P = "W9 LazyVim's auto_create_dir on " .. t[1] .. ": "
      local seen = R.set.seen or {}
      local name = tostring(R.set.name)
      local want = t[2] and t[2]:find("ipynb", 1, true) and ("jupynvim://stub" .. tostring(R.set.nbpath)) or name
      V.chk(P .. "the hook ran once, for the buffer written", #seen == 1 and seen[1].buf == R.set.buf, V.dump({ seen, R.set.buf }))
      if t.url then
        V.chk(P .. "it was given the address " .. want .. " and left it alone (no folder made on this machine)",
              seen[1] and seen[1].match == want and seen[1].skipped == true, V.dump({ seen, want }))
      else
        V.chk(P .. "it was given the notebook's path, made its folder (there already) and went on",
              seen[1] and (vim.uv.fs_realpath(seen[1].match) or seen[1].match) == (vim.uv.fs_realpath(R.set.path) or R.set.path)
              and not seen[1].skipped, V.dump({ seen, R.set.path }))
      end
      V.chk(P .. "no error and no warning said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
      local saved
      if R.set.is_notebook then
        local d = V.disk(R.set.path)
        saved = d and d.c3 == "z=3  \nprint(z)" and d.m2 == "# notes"
      else
        local f = io.open(R.set.path)
        saved = f and f:read("*a") == "one\ntwo!\n"
        if f then f:close() end
      end
      V.chk(P .. "the save went through (the file holds the edit, the buffer is saved)", saved and R.set.modified == false,
            V.dump({ R.set.modified, R.set.is_notebook and V.disk(R.set.path) }))
      V.chk(P .. "nothing was made where the hook would have made the remote's folders", R.set.blocker_kept == true)
    end,
  })
end

-- The save hooks a notebook on a remote is given by its own buffer (Neovim's for a language
-- server: willSave, willSaveWaitUntil, didSave) and conform's (LazyVim's way and conform's own
-- format_on_save) still run when its events name it by its address.
for _, mode in ipairs({ "text", "notebook" }) do
  case("W9 a notebook on a remote: a language server's save hooks [" .. mode .. " mode]", {
    run = function(H)
      local name = H.fake(mode, { "--save" })
      local buf, rhome = remote_child(H, "R.ipynb")
      H.set("path", rhome .. "/R.ipynb")
      H.set("attached", H.client(buf, name) ~= nil)
      H.record(rhome .. "/R.ipynb", buf)
      vim.cmd("write")
      H.wait(function() return false end, 600)
      H.set("modified", vim.bo[buf].modified)
    end,
    verify = function(R, V)
      local P = "W9 remote notebook, " .. mode .. " mode: "
      local log = R.set.fake_log
      local ev = V.events_of(R)
      local d = V.disk(R.set.path)
      V.chk(P .. "the server is attached and the events fired once each", R.set.attached == true and #ev == 2,
            V.dump({ R.set.attached, V.names(ev) }))
      if mode == "text" then
        V.chk(P .. "textDocument/willSave sent once, willSaveWaitUntil asked once, didSave sent once, in that order",
              V.count(log, "textDocument/willSave") == 1 and V.count(log, "textDocument/willSaveWaitUntil") == 1
              and V.count(log, "textDocument/didSave") == 1
              and V.order(log, { "textDocument/willSave", "textDocument/willSaveWaitUntil", "textDocument/didSave" }),
              V.dump({ V.count(log, "textDocument/willSave"), V.count(log, "textDocument/willSaveWaitUntil"), V.count(log, "textDocument/didSave") }))
        V.chk(P .. "the server's edit reached the code rows only, on the remote",
              d.c1 == "# saved\nx=1\ny=2" and d.m2 == "# notes" and d.c3 == "z=3\nprint(z)", V.dump(d))
        local saves = V.received(log, "textDocument/didSave")
        V.chk(P .. "didSave's text is the code view of the saved notebook",
              saves[1] and ev[2] and saves[1].params.text == ev[2].code_view, V.dump({ saves[1] and saves[1].params.text, ev[2] and ev[2].code_view }))
      else
        V.chk(P .. "notebookDocument/didSave sent once, no textDocument/didSave", V.count(log, "notebookDocument/didSave") == 1
              and V.count(log, "textDocument/didSave") == 0, V.dump({ V.count(log, "notebookDocument/didSave"), V.count(log, "textDocument/didSave") }))
        V.chk(P .. "the file is as it was", d.c1 == "x=1\ny=2" and d.m2 == "# notes" and d.c3 == "z=3\nprint(z)", V.dump(d))
      end
      V.chk(P .. "saved, no error said", R.set.modified == false and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ R.set.modified, R.notes }))
    end,
  })
end

for _, how in ipairs({ "LazyVim's way", "format_on_save" }) do
  case("W9 a notebook on a remote: conform, " .. how, {
    run = function(H)
      local opts = { formatters_by_ft = { python = { "fakefmt" } } }
      if how == "format_on_save" then opts.format_on_save = { timeout_ms = 2000, lsp_format = "fallback" } end
      H.conform(opts)
      local buf, rhome = remote_child(H, "R.ipynb")
      H.set("path", rhome .. "/R.ipynb")
      if how ~= "format_on_save" then lazyvim_hook(buf) end
      vim.cmd("write")
      H.wait(function() return false end, 600)
      H.set("modified", vim.bo[buf].modified)
    end,
    verify = function(R, V)
      local P = "W9 remote notebook, conform " .. how .. ": "
      local d = V.disk(R.set.path)
      V.chk(P .. "the code cells are formatted on the remote, the markdown cell is as it was",
            d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes", V.dump(d))
      V.chk(P .. "saved, no error said", R.set.modified == false and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ R.set.modified, R.notes }))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- W21 to W24 (T22, F20): the hooks that make the folder of a file on save (the one-line snippet, vim-mkdir,
-- LazyVim's auto_create_dir, AstroNvim's create_dir, a snippet that checks <afile> and 'buftype') on the save of a
-- notebook or a file of another machine
-- ═══════════════════════════════════════════════════════════════════════════
local ENV22 = vim.env.JUPYNVIM_TEST_LSP_ENV
local VMKDIR22 = (ENV22 and ENV22 ~= "") and (ENV22 .. "/plugins/vim-mkdir") or nil
local function have_vmkdir22() return VMKDIR22 ~= nil and vim.uv.fs_stat(VMKDIR22 .. "/plugin/mkdir.vim") ~= nil end
local function have_fmtnvim22()
  return ENV22 ~= nil and ENV22 ~= "" and vim.uv.fs_stat(ENV22 .. "/plugins/formatter.nvim") ~= nil
    and vim.uv.fs_stat(ENV22 .. "/py/bin/black") ~= nil
end

-- plugin/mkdir.vim of pbrisbin/vim-mkdir at the pin of tests/lib/lsp/provision.sh, byte for byte (a check below
-- compares it with the plugin in the provisioned folder when there is one)
local MKDIR_VIM22 = table.concat({
  [[if exists("g:mkdir_loaded")]],
  [[  finish]],
  [[endif]],
  [[]],
  [[let g:mkdir_loaded = 1]],
  [[]],
  [[function s:Mkdir()]],
  [[  let dir = expand('%:p:h')]],
  [[]],
  [[  if dir =~ '://']],
  [[    return]],
  [[  endif]],
  [[]],
  [[  if !isdirectory(dir)]],
  [[    call mkdir(dir, 'p')]],
  [[    echo 'Created non-existing directory: '.dir]],
  [[  endif]],
  [[endfunction]],
  [[]],
  [[autocmd BufWritePre * call s:Mkdir()]],
}, "\n") .. "\n"

-- the hooks, each as its source writes it; the Lua ones record what they were given in `seen`
local HOOKS22 = {
  -- the one-line snippet of answers and dotfiles
  NAIVE = function() vim.cmd([[autocmd BufWritePre * call mkdir(expand("<afile>:p:h"), "p")]]) end,
  -- the same line on the event after the write
  NAIVEPOST = function() vim.cmd([[autocmd BufWritePost * call mkdir(expand("<afile>:p:h"), "p")]]) end,
  -- vim-mkdir: from the provisioned folder when there is one, else the same script from a file of the case
  VMKDIR = function(H)
    if have_vmkdir22() then
      vim.opt.runtimepath:prepend(VMKDIR22)
      vim.cmd("runtime plugin/mkdir.vim")
    else
      local p = H.dir .. "/mkdir.vim"
      local f = assert(io.open(p, "w"))
      f:write(MKDIR_VIM22)
      f:close()
      vim.cmd("source " .. vim.fn.fnameescape(p))
    end
  end,
  -- LazyVim: lazyvim/config/autocmds.lua, auto_create_dir
  LAZY = function(_, seen)
    vim.api.nvim_create_autocmd({ "BufWritePre" }, {
      group = vim.api.nvim_create_augroup("lazyvim_auto_create_dir", { clear = true }),
      callback = function(event)
        seen[#seen + 1] = { hook = "LAZY", match = event.match, file = event.file, buf = event.buf }
        if event.match:match("^%w%w+:[\\/][\\/]") then
          seen[#seen].skipped = true
          return
        end
        local file = vim.uv.fs_realpath(event.match) or event.match
        vim.fn.mkdir(vim.fn.fnamemodify(file, ":p:h"), "p")
      end,
    })
  end,
  -- AstroNvim: astrocore's autocmds, create_dir
  ASTRO = function(_, seen)
    vim.api.nvim_create_autocmd("BufWritePre", {
      group = vim.api.nvim_create_augroup("create_dir", { clear = true }),
      desc = "Automatically create parent directories if they don't exist when saving a file",
      callback = function(args)
        seen[#seen + 1] = { hook = "ASTRO", match = args.match, file = args.file, buf = args.buf }
        if vim.api.nvim_buf_is_valid(args.buf) and vim.bo[args.buf].buflisted and not args.file:match "^%w%w+:[\\/][\\/]" then
          vim.fn.mkdir(vim.fn.fnamemodify(vim.uv.fs_realpath(args.match) or args.match, ":p:h"), "p")
        else
          seen[#seen].skipped = true
        end
      end,
    })
  end,
  -- a snippet that checks <afile> and 'buftype'
  SNIP = function()
    vim.cmd([[autocmd BufWritePre * if &buftype !~# '^\%(nofile\|terminal\|prompt\|quickfix\|help\)$' && expand('<afile>') !~# '^\w\+://' | call mkdir(expand('<afile>:p:h'), 'p') | endif]])
  end,
}

-- the folders under `root` (the case's own state folders left out: their content is the editor's and the backend's)
local function dirs22(root)
  local out = {}
  local function walk(d, rel)
    local h = vim.uv.fs_scandir(d)
    if not h then return end
    while true do
      local name, t = vim.uv.fs_scandir_next(h)
      if not name then break end
      if t == "directory" and not (rel == "" and (name == "xdg" or name == "rhome" or name == "home" or name == "bin")) then
        out[#out + 1] = rel .. name
        walk(d .. "/" .. name, rel .. name .. "/")
      end
    end
  end
  walk(root, "")
  table.sort(out)
  return out
end

-- what a save may not leave a trace in: the buffer's name and the buffer list, each window's buffer and alternate
-- file, 'autochdir', the working folder, and the `[Not edited]` flag of the buffer (`:file` says it)
local function state22(buf)
  local bufs, wins = {}, {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    bufs[#bufs + 1] = { b, vim.api.nvim_buf_get_name(b), vim.bo[b].buflisted, vim.api.nvim_buf_is_loaded(b) }
  end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    wins[#wins + 1] = { w, vim.api.nvim_win_get_buf(w), vim.api.nvim_win_call(w, function() return vim.fn.bufnr("#") end) }
  end
  local file = vim.api.nvim_buf_call(buf, function() return vim.api.nvim_exec2("file", { output = true }).output end)
  return {
    name = vim.api.nvim_buf_get_name(buf), shown = vim.fn.bufname(buf), bufs = bufs, wins = wins, autochdir = vim.o.autochdir,
    cwd = vim.fn.getcwd(),
    eventignore = vim.o.eventignore, not_edited = file:find("[Not edited]", 1, true) ~= nil,
  }
end

-- opens the place of a case, `mode` the cell mode of a notebook; the window's folder is <case>/cwd afterwards.
-- Places: "local" a notebook of this machine; "real" a notebook on the stub remote at its own path; "blocker" the same
-- notebook at the path a real remote has as this machine meets it on macOS (/home/ubuntu/...: under a FILE here, so no
-- folder can be made and mkdir says E739); "free" at a path whose folders could be made, as Linux meets it (under a
-- folder that is not there); "file" a jupynvim:// file of the same remote. Answers the buffer and the path of the file
-- that holds what is saved.
local function open22(H, place, mode)
  local cwd = H.dir .. "/cwd"
  vim.fn.mkdir(cwd, "p")
  local buf, disk_path
  if place == "local" then
    disk_path = H.nb()
    buf = H.open(disk_path)
  elseif place == "file" then
    local rhome
    buf, rhome = remote_child(H, "x.txt")
    disk_path = rhome .. "/x.txt"
  else
    local rhome
    buf, rhome = remote_child(H, "R.ipynb")
    disk_path = rhome .. "/R.ipynb"
    if place ~= "real" then
      local top = H.dir .. (place == "blocker" and "/notafolder" or "/free")
      if place == "blocker" then
        local f = assert(io.open(top, "w"))
        f:write("a file\n")
        f:close()
      end
      -- (the notebook's path as the editor holds it: its name and its path; the backend saves by session)
      local fake = top .. "/rhome/R.ipynb"
      H.NB.get(buf).path = fake
      vim.api.nvim_buf_set_name(buf, fake)
    end
  end
  vim.cmd.cd(vim.fn.fnameescape(cwd))
  if place ~= "file" and mode == "edit" then H.CM.enter_edit(buf) end
  return buf, disk_path
end

-- the text of the file of a jupynvim:// case
local function text22(p)
  local f = io.open(p)
  local t = f and f:read("*a") or ""
  if f then f:close() end
  return t
end

-- `o`: place, mode, hooks (names of HOOKS22), writes (2): the hooks installed, LATER after them, `writes` times an
-- edit and :w; what is left of it is in H.set
local function save22(H, o)
  local buf, disk_path = open22(H, o.place, o.mode)
  local cwd = H.dir .. "/cwd"
  local seen = {}
  H.set("seen", seen)
  vim.g.later = 0
  for _, n in ipairs(o.hooks) do HOOKS22[n](H, seen) end
  vim.cmd([[autocmd BufWritePre * let g:later += 1]])
  if o.place == "file" then
    H.record(nil, buf, function() return text22(disk_path) end)
  else
    H.record(disk_path, buf)
  end
  local nb = H.NB.get(buf)
  H.set("name", vim.api.nvim_buf_get_name(buf))
  H.set("buf", buf)
  H.set("disk_path", disk_path)
  H.set("nbpath", nb and nb.path)
  H.set("before", { cwd = dirs22(cwd), tmp = dirs22(H.dir) })
  local writes = o.writes or 2
  for i = 1, writes do
    if o.place == "file" then
      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "two" .. string.rep("!", i) })
    elseif o.mode == "edit" then
      local r = H.cell_rows(buf).c3.start
      vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3" .. string.rep(" ", i) })
    end
    vim.cmd("write")
    H.wait(function() return false end, 300)
  end
  H.set("after", { cwd = dirs22(cwd), tmp = dirs22(H.dir) })
  H.set("later", vim.g.later)
  H.set("messages", vim.api.nvim_exec2("messages", { output = true }).output)
  H.set("modified", vim.bo[buf].modified)
  H.set("jfolder", vim.fn.isdirectory(cwd .. "/jupynvim:") == 1)
  H.set("free", vim.fn.isdirectory(H.dir .. "/free") == 1)
  H.set("name_after", vim.api.nvim_buf_get_name(buf))
end

-- the checks every W21 case has
local function verify22(P, R, V, o)
  local writes = o.writes or 2
  local ev = V.events_of(R)
  V.chk(P .. "BufWritePre and BufWritePost fired once each for each :w, in order",
        #ev == 2 * writes and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost", V.dump(V.names(ev)))
  V.chk(P .. "the hook defined after them ran once for each :w (an error of an earlier hook ends the event for it)",
        R.set.later == writes, tostring(R.set.later))
  V.chk(P .. "nothing said at WARN or ERROR", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  local m = R.set.messages or ""
  V.chk(P .. ":messages has no E739 and no `Created non-existing directory`",
        not m:find("E739", 1, true) and not m:find("Created non-existing directory", 1, true), m:sub(1, 300))
  V.chk(P .. "no folder was made, under the window's folder or under the case's",
        vim.deep_equal(R.set.before, R.set.after), V.dump({ R.set.before, R.set.after }))
  V.chk(P .. "no jupynvim: folder under the window's folder and no folder of the remote's path here",
        R.set.jfolder == false and R.set.free == false, V.dump({ R.set.jfolder, R.set.free }))
  if o.place == "file" then
    V.chk(P .. "the file on the remote holds the last edit and the buffer is saved",
          V.read(R.set.disk_path) == "one\ntwo" .. string.rep("!", writes) .. "\n" and R.set.modified == false,
          V.dump({ V.read(R.set.disk_path), R.set.modified }))
  elseif o.mode == "edit" then
    local d = V.disk(R.set.disk_path)
    V.chk(P .. "the notebook holds the last edit and the buffer is saved",
          d.c3 == "z=3" .. string.rep(" ", writes) .. "\nprint(z)" and d.m2 == "# notes" and R.set.modified == false, V.dump({ d, R.set.modified }))
  else
    V.chk(P .. "the buffer is saved", R.set.modified == false and #ev == 2 * writes, tostring(R.set.modified))
  end
  V.chk(P .. "the buffer has its name after the saves", R.set.name_after == R.set.name, V.dump({ R.set.name, R.set.name_after }))
  -- the hooks that skip an address (LazyVim's, AstroNvim's): their probe says skipped for a file of another
  -- machine and not for a notebook of this one
  local remote = o.place ~= "local"
  local n = 0
  for _, h in ipairs(o.hooks) do if h == "LAZY" or h == "ASTRO" then n = n + 1 end end
  if n > 0 then
    local seen = R.set.seen or {}
    local ok = #seen == n * writes
    for _, s in ipairs(seen) do
      if s.buf ~= R.set.buf or (s.skipped == true) ~= remote then ok = false end
    end
    V.chk(P .. "LazyVim's and AstroNvim's hooks ran for each :w and " .. (remote and "skipped" or "did not skip") .. " the name",
          ok, V.dump(seen))
  end
end

local PLACE_LABEL22 = {
  ["local"] = "a local notebook", real = "a remote notebook", blocker = "a remote notebook (E739: its folder is under a file here)",
  free = "a remote notebook (its folders could be made here)", file = "a jupynvim:// file",
}
local HOOKSETS22 = {
  { id = "NAIVE+VMKDIR", hooks = { "NAIVE", "VMKDIR" }, modes = { "command", "edit" } },
  { id = "NAIVE", hooks = { "NAIVE" } },
  { id = "NAIVE after the write", hooks = { "NAIVEPOST" } },
  { id = "VMKDIR", hooks = { "VMKDIR" } },
  { id = "LAZY", hooks = { "LAZY" } },
  { id = "ASTRO", hooks = { "ASTRO" } },
  { id = "SNIP", hooks = { "SNIP" } },
  { id = "VMKDIR+NAIVE+LAZY+ASTRO+SNIP", hooks = { "VMKDIR", "NAIVE", "LAZY", "ASTRO", "SNIP" } },
}
for _, hs in ipairs(HOOKSETS22) do
  for _, place in ipairs({ "local", "blocker", "free", "file" }) do
    for _, mode in ipairs(place == "file" and { "command" } or hs.modes or { "command" }) do
      local o = { place = place, mode = mode, hooks = hs.hooks }
      local label = ("W21 %s on %s%s"):format(hs.id, PLACE_LABEL22[place], place == "file" and "" or (", " .. mode .. " mode"))
      case(label, {
        run = function(H) save22(H, o) end,
        verify = function(R, V) verify22(label .. ": ", R, V, o) end,
      })
    end
  end
end

-- the copy of vim-mkdir's script the cases use without the provisioned folder is the script at the pin
case("W21 the copy of vim-mkdir's script is the pinned script", {
  skip = function() if not have_vmkdir22() then return "JUPYNVIM_TEST_LSP_ENV has no plugins/vim-mkdir" end end,
  run = function(H) H.set("pinned", text22(VMKDIR22 .. "/plugin/mkdir.vim")) end,
  verify = function(R, V)
    V.chk("W21 the copy of vim-mkdir's script is the pinned script, byte for byte", R.set.pinned == MKDIR_VIM22, V.dump({ R.set.pinned, MKDIR_VIM22 }))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W22 the guards of T16 hold with the rename: LazyVim's and AstroNvim's hooks skip the address, conform's format on
-- save gives its formatter the notebook's own path, Neovim's willSave and didSave name its file URI, T18's formatter.nvim
-- scratch is named after its path
-- ═══════════════════════════════════════════════════════════════════════════
for _, place in ipairs({ "real", "file", "local" }) do
  local o = { place = place, mode = "command", hooks = { "LAZY", "ASTRO" } }
  local label = "W22 LazyVim's auto_create_dir and AstroNvim's create_dir on " .. PLACE_LABEL22[place]
  case(label, {
    run = function(H) save22(H, o) end,
    verify = function(R, V)
      verify22(label .. ": ", R, V, o)
      -- (the name each was given: the address of a notebook on a remote, the notebook's or file's own name otherwise)
      local want = place == "real" and ("jupynvim://stub" .. tostring(R.set.nbpath)) or R.set.name
      local ok = #(R.set.seen or {}) > 0
      for _, s in ipairs(R.set.seen or {}) do
        local m = vim.uv.fs_realpath(s.match) or s.match
        local w = vim.uv.fs_realpath(want) or want
        if m ~= w or s.file ~= s.match then ok = false end
      end
      V.chk(label .. ": the name they were given (<afile>, match) is " .. want, ok, V.dump({ R.set.seen, want }))
    end,
  })
end

-- conform's format_on_save through the plugin (lsp/format.lua): the formatter is given the notebook's own path as
-- before; a hook that calls conform.format (LazyVim's way) formats the same cells
local function recfmt22(names)
  return {
    format = function(_, ctx, lines, callback)
      names[#names + 1] = ctx.filename
      local out = {}
      for i, line in ipairs(lines) do
        local n, v = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
        out[i] = n and (n .. " = " .. v) or line
      end
      callback(nil, out)
    end,
  }
end
for _, how in ipairs({ "format_on_save", "LazyVim's way" }) do
  case("W22 conform " .. how .. " on a remote notebook", {
    run = function(H)
      local names = {}
      H.set("filenames", names)
      local opts = { formatters_by_ft = { python = { "recfmt" } }, formatters = { recfmt = recfmt22(names) } }
      if how == "format_on_save" then opts.format_on_save = { timeout_ms = 2000, lsp_format = "never" } end
      H.conform(opts)
      local buf, rhome = remote_child(H, "R.ipynb")
      H.set("path", rhome .. "/R.ipynb")
      H.set("name", vim.api.nvim_buf_get_name(buf))
      H.set("cwd", vim.fn.getcwd())
      if how ~= "format_on_save" then lazyvim_hook(buf) end
      vim.cmd("write")
      H.wait(function() return false end, 600)
      H.set("modified", vim.bo[buf].modified)
      H.set("name_after", vim.api.nvim_buf_get_name(buf))
    end,
    verify = function(R, V)
      local P = "W22 conform " .. how .. " on a remote notebook: "
      local d = V.disk(R.set.path)
      V.chk(P .. "the code cells c1 and c3 are formatted on the remote, the markdown cell is as it was",
            d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes", V.dump(d))
      V.chk(P .. "saved, nothing said at WARN or ERROR", R.set.modified == false and #V.level_notes(R, vim.log.levels.WARN) == 0,
            V.dump({ R.set.modified, R.notes }))
      V.chk(P .. "the formatter ran", #(R.set.filenames or {}) >= 1, V.dump(R.set.filenames))
      -- (conform gives a buffer with a 'buftype', a notebook's acwrite, the file `unnamed_temp.py` of the working folder;
      -- a local notebook gets the file next to it instead, W5c, but a remote notebook's folder is not on this machine:
      -- never the address the buffer is named by during the save event)
      local want = tostring(R.set.cwd) .. "/unnamed_temp.py"
      local ok = #(R.set.filenames or {}) >= 1
      for _, n in ipairs(R.set.filenames or {}) do if n ~= want then ok = false end end
      V.chk(P .. "the formatter was given conform's file of a buffer with no file here, " .. want .. ", never the address",
            ok, V.dump({ R.set.filenames, want }))
      V.chk(P .. "the buffer has its name again", R.set.name_after == R.set.name, V.dump({ R.set.name_after, R.set.name }))
    end,
  })
end

-- Neovim's willSave, willSaveWaitUntil and didSave (and the notebook protocol's didSave): the file URI the server holds
for _, mode in ipairs({ "text", "notebook" }) do
  case("W22 Neovim's save notifications name the notebook's file URI on a remote notebook [" .. mode .. " mode]", {
    run = function(H)
      local name = H.fake(mode, { "--save" })
      local buf, rhome = remote_child(H, "R.ipynb")
      H.set("path", rhome .. "/R.ipynb")
      H.set("attached", H.client(buf, name) ~= nil)
      H.set("uri", vim.uri_from_bufnr(buf))
      vim.cmd("write")
      H.wait(function() return false end, 600)
      H.set("modified", vim.bo[buf].modified)
    end,
    verify = function(R, V)
      local P = "W22 save notifications on a remote notebook, " .. mode .. " mode: "
      local log = R.set.fake_log
      local uri = tostring(R.set.uri)
      V.chk(P .. "the server is attached and the notebook's URI is a file URI", R.set.attached == true and uri:find("^file://") ~= nil, uri)
      local function uris(method, f)
        local out = {}
        for _, m in ipairs(V.received(log, method)) do out[#out + 1] = f(m.params) end
        return out
      end
      local function all_are(list) for _, u in ipairs(list) do if u ~= uri then return false end end return #list >= 1 end
      if mode == "text" then
        local will = uris("textDocument/willSave", function(p) return p.textDocument.uri end)
        local wait = uris("textDocument/willSaveWaitUntil", function(p) return p.textDocument.uri end)
        local did = uris("textDocument/didSave", function(p) return p.textDocument.uri end)
        V.chk(P .. "willSave, willSaveWaitUntil and didSave each named " .. uri,
              #will == 1 and #wait == 1 and #did == 1 and all_are(will) and all_are(wait) and all_are(did), V.dump({ will, wait, did }))
      else
        local did = uris("notebookDocument/didSave", function(p) return p.notebookDocument.uri end)
        V.chk(P .. "notebookDocument/didSave named " .. uri, #did == 1 and all_are(did), V.dump(did))
      end
      local text = V.read(log) or ""
      V.chk(P .. "no message to the server names the address (jupynvim://)", not text:find("jupynvim://", 1, true), "")
      V.chk(P .. "saved, nothing said", R.set.modified == false and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ R.set.modified, R.notes }))
    end,
  })
end

-- A save is no rename: the server holds the notebook from its open on, across every save. Neovim's change tracking
-- compares the name of the buffer at each save with the one it read at the attach and tells the server a name that
-- changed as a close of the old document and an open of the new one (the server drops the notebook, its diagnostics
-- go away and come back); a remote notebook goes by its address while its save events run, which it must never take
-- for a rename.
for _, mode in ipairs({ "text", "notebook" }) do
  case("W22 a remote notebook stays open on the server across two saves [" .. mode .. " mode]", {
    run = function(H)
      local name = H.fake(mode, { "--save" })
      local buf = remote_child(H, "R.ipynb")
      H.set("attached", H.client(buf, name) ~= nil)
      H.set("uri", vim.uri_from_bufnr(buf))
      for i = 1, 2 do
        vim.cmd("write")
        H.wait(function() return false end, 500)
        H.set("modified" .. i, vim.bo[buf].modified)
      end
    end,
    verify = function(R, V)
      local P = "W22 a remote notebook across two saves, " .. mode .. " mode: "
      local log = R.set.fake_log
      local uri = tostring(R.set.uri)
      V.chk(P .. "the server is attached and the notebook's URI is a file URI", R.set.attached == true and uri:find("^file://") ~= nil, uri)
      local c = {}
      for _, m in ipairs({ "textDocument/didOpen", "textDocument/didClose", "notebookDocument/didOpen", "notebookDocument/didClose",
                           "textDocument/didSave", "notebookDocument/didSave" }) do
        c[m] = V.count(log, m)
      end
      local kind = mode == "text" and "textDocument" or "notebookDocument"
      local other = mode == "text" and "notebookDocument" or "textDocument"
      V.chk(P .. "the server was told of both saves (" .. kind .. "/didSave twice)", c[kind .. "/didSave"] == 2, V.dump(c))
      V.chk(P .. "the notebook was opened once (" .. kind .. "/didOpen) and never closed (" .. kind .. "/didClose)",
            c[kind .. "/didOpen"] == 1 and c[kind .. "/didClose"] == 0, V.dump(c))
      V.chk(P .. "no " .. other .. "/didOpen or didClose either", c[other .. "/didOpen"] == 0 and c[other .. "/didClose"] == 0, V.dump(c))
      local opened = V.received(log, kind .. "/didOpen")
      local ouri = opened[1] and (mode == "text" and opened[1].params.textDocument.uri or opened[1].params.notebookDocument.uri)
      V.chk(P .. "the one open named " .. uri, ouri == uri, V.dump(opened[1]))
      V.chk(P .. "saved both times, nothing said at WARN or ERROR",
            R.set.modified1 == false and R.set.modified2 == false and #V.level_notes(R, vim.log.levels.WARN) == 0,
            V.dump({ R.set.modified1, R.set.modified2, R.notes }))
    end,
  })
end

-- the same with a real server, as a user sees it: the diagnostic of a remote notebook stays on the screen through its
-- saves (a close and an open would clear it until the server has read the notebook again)
local function have_basedpyright22()
  return ENV22 ~= nil and ENV22 ~= "" and vim.fn.executable(ENV22 .. "/py/bin/basedpyright-langserver") == 1
end
case("W22 a remote notebook keeps its diagnostics through two saves, with basedpyright", {
  skip = function() if not have_basedpyright22() then return "JUPYNVIM_TEST_LSP_ENV has no basedpyright" end end,
  run = function(H)
    local cells = { { "code", "x = 1\nprint(undefined_name)" }, { "markdown", "# notes" }, { "code", "z = 3\nprint(z)" } }
    H.real({ "basedpyright" })
    local buf = remote_child(H, "R.ipynb", cells)
    H.set("attached", H.real_client(buf, "basedpyright") ~= nil)
    local seq = {}
    vim.api.nvim_create_autocmd("DiagnosticChanged", { buffer = buf, callback = function()
      seq[#seq + 1] = #vim.diagnostic.get(buf)
    end })
    H.wait(function() return #vim.diagnostic.get(buf) > 0 end, 30000)
    -- (the server has settled: its first answers are in)
    H.wait(function() return false end, 1500)
    H.set("before", #vim.diagnostic.get(buf))
    for i = 1, 2 do
      seq[#seq + 1] = "write " .. i
      vim.cmd("write")
      H.wait(function() return false end, 3000)
      H.set("modified" .. i, vim.bo[buf].modified)
    end
    H.set("after", #vim.diagnostic.get(buf))
    H.set("seq", seq)
  end,
  verify = function(R, V)
    local P = "W22 a remote notebook with basedpyright, two saves: "
    V.chk(P .. "the server is attached and gives the notebook its diagnostic (undefined_name)", R.set.attached == true and (R.set.before or 0) >= 1,
          V.dump({ R.set.attached, R.set.before }))
    local gone, saved = false, false
    for _, s in ipairs(R.set.seq or {}) do
      if type(s) == "string" then saved = true elseif saved and s == 0 then gone = true end
    end
    V.chk(P .. "the diagnostics never went away after a save", saved and not gone, V.dump(R.set.seq))
    V.chk(P .. "the diagnostic is there after both saves", R.set.after == R.set.before, V.dump({ R.set.before, R.set.after }))
    V.chk(P .. "saved both times", R.set.modified1 == false and R.set.modified2 == false, V.dump({ R.set.modified1, R.set.modified2 }))
  end,
})

-- T18's formatter.nvim (the README's autocmd): the scratch of the code view keeps the notebook's own name
case("W22 formatter.nvim on a remote notebook: its scratch is named after the notebook's path", {
  skip = function() if not have_fmtnvim22() then return "JUPYNVIM_TEST_LSP_ENV has no plugins" end end,
  run = function(H)
    vim.env.PATH = ENV22 .. "/py/bin:" .. vim.env.PATH
    vim.opt.runtimepath:prepend(ENV22 .. "/plugins/formatter.nvim")
    vim.cmd("runtime plugin/formatter.vim")
    require("formatter.util")
    require("formatter").setup({ logging = true, log_level = vim.log.levels.WARN,
                                 filetype = { python = { require("formatter.filetypes.python").black } } })
    vim.cmd([[
      augroup FormatAutogroup
        autocmd!
        autocmd BufWritePost * FormatWrite
      augroup END
    ]])
    local buf, rhome = remote_child(H, "R.ipynb")
    H.set("path", rhome .. "/R.ipynb")
    H.set("name", vim.api.nvim_buf_get_name(buf))
    vim.cmd("write")
    H.wait(function()
      local d = H.disk(rhome .. "/R.ipynb")
      return d ~= nil and d.c1 == "x = 1\ny = 2"
    end, 20000)
    H.wait(function() return false end, 400)
    local scratches = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local n = vim.api.nvim_buf_get_name(b)
      if b ~= buf and n:find("%.ipynb%.%w+$") then scratches[#scratches + 1] = n end
    end
    H.set("scratches", scratches)
    H.set("modified", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local P = "W22 formatter.nvim on a remote notebook: "
    local d = V.disk(R.set.path)
    V.chk(P .. "the code cells are formatted on the remote (black)", d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)" and d.m2 == "# notes", V.dump(d))
    V.chk(P .. "one scratch, named " .. tostring(R.set.name) .. ".py (the notebook's own name, never its address)",
          #(R.set.scratches or {}) == 1 and R.set.scratches[1] == tostring(R.set.name) .. ".py", V.dump(R.set.scratches))
    V.chk(P .. "nothing said at WARN or ERROR", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W23 no trace: after a save the buffer has its name, no buffer is named by the address, the buffer list, each window's
-- alternate file, 'autochdir', 'eventignore' and the working folder are as before and `:file` says no `[Not edited]`;
-- what a hook reads for the language servers' sake (vim.uri_from_bufnr, vim.uri_to_bufnr) is the file URI
-- W24 what a hook reads: inside BufWritePre and BufWritePost the notebook of a remote is named by its address (%,
-- nvim_buf_get_name(0), <afile>), a local notebook by its path
-- ═══════════════════════════════════════════════════════════════════════════
-- a recorder of what a hook of `event` is given for the buffer being written, in `log`
local function reader22(log, events)
  for _, ev in ipairs(events or { "BufWritePre", "BufWritePost" }) do
    vim.api.nvim_create_autocmd(ev, {
      group = vim.api.nvim_create_augroup("save_spec_reader22_" .. ev, { clear = true }), pattern = "*",
      callback = function(a)
        local rec = {
          event = ev, buf = a.buf, cur = vim.api.nvim_get_current_buf(), file = a.file, match = a.match,
          pct = vim.fn.expand("%"), pctp = vim.fn.expand("%:p"), bufname = vim.fn.bufname("%"),
          get0 = vim.api.nvim_buf_get_name(0), get = vim.api.nvim_buf_get_name(a.buf), afile = vim.fn.expand("<afile>"),
          amatch = vim.fn.expand("<amatch>"),
        }
        local ok, u = pcall(vim.uri_from_bufnr, a.buf)
        rec.uri = ok and u or nil
        ok, u = pcall(vim.uri_from_bufnr, 0)
        rec.uri0 = ok and u or nil
        ok, u = pcall(vim.uri_to_bufnr, rec.uri or "")
        rec.back = ok and u or nil
        log[#log + 1] = rec
      end,
    })
  end
end

-- a remote notebook (at the path a real remote has, under a file here) with an alternate file in each window
local function trace_open22(H, o)
  local cwd = H.dir .. "/cwd"
  vim.fn.mkdir(cwd, "p")
  for _, n in ipairs({ "other.txt", "other2.txt" }) do
    local f = assert(io.open(cwd .. "/" .. n, "w"))
    f:write("o\n")
    f:close()
  end
  local buf, disk_path = open22(H, "blocker", "edit")
  if not o.noalt then
    vim.cmd("edit " .. vim.fn.fnameescape(cwd .. "/other.txt"))
    vim.cmd("buffer " .. buf)
  end
  -- (a notebook is shown in one window: the plugin closes the duplicates of its window)
  if o.elsewhere then
    -- the notebook's window is not the current one: another window shows another file, which has its own alternate
    vim.cmd("split")
    vim.cmd("edit " .. vim.fn.fnameescape(cwd .. "/other2.txt"))
    vim.cmd("edit " .. vim.fn.fnameescape(cwd .. "/other.txt"))
  elseif o.hidden then
    -- the notebook is in no window
    vim.o.hidden = true
    vim.cmd("edit " .. vim.fn.fnameescape(cwd .. "/other2.txt"))
  end
  vim.o.autochdir = o.autochdir == true
  return buf, disk_path, cwd
end

-- :w, :wall (with a local notebook too) and a hook that raises: the state before and after each save
for _, o in ipairs({
  { id = "autochdir off", autochdir = false },
  { id = "autochdir on", autochdir = true },
  { id = "the window has no alternate file", autochdir = false, noalt = true },
  { id = ":wall, the notebook in a window that is not the current one", autochdir = false, wall = true, elsewhere = true },
  { id = ":wall, the notebook in no window", autochdir = false, wall = true, hidden = true },
  { id = ":wall with a local and a remote notebook", autochdir = false, wall = true, with_local = true },
  { id = "'autochdir' on and a jupynvim: folder an older version made is there", autochdir = true, stale = true },
  { id = "a hook that raises", autochdir = false, raise = true },
  { id = "a hook that raises, 'autochdir' on", autochdir = true, raise = true },
}) do
  local label = "W23 no trace of the rename, a remote notebook, " .. o.id
  case(label, {
    run = function(H)
      local buf, disk_path, cwd = trace_open22(H, o)
      local lbuf
      if o.with_local then
        local lp = H.nb(nil, "loc")
        lbuf = H.open(lp)
        H.CM.enter_edit(lbuf)
        vim.cmd("buffer " .. buf)
        H.set("lpath", lp)
      end
      local log = {}
      H.set("hooks", log)
      HOOKS22.NAIVE()
      HOOKS22.VMKDIR(H)
      vim.g.later = 0
      vim.cmd([[autocmd BufWritePre * let g:later += 1]])
      reader22(log)
      if o.raise then
        vim.api.nvim_create_autocmd("BufWritePre", {
          group = vim.api.nvim_create_augroup("save_spec_raise22", { clear = true }), pattern = "*",
          callback = function(a) if a.buf == buf then error("boom in a hook") end end,
        })
      end
      H.set("buf", buf)
      H.set("lbuf", lbuf)
      H.set("disk_path", disk_path)
      H.set("name", vim.api.nvim_buf_get_name(buf))
      H.set("nbpath", H.NB.get(buf).path)
      H.set("uri", vim.uri_from_bufnr(buf))
      local r = H.cell_rows(buf).c3.start
      vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3 " })
      if lbuf then
        local lr = H.cell_rows(lbuf).c3.start
        vim.api.nvim_buf_set_lines(lbuf, lr, lr + 1, false, { "z=3 " })
        H.set("lname", vim.api.nvim_buf_get_name(lbuf))
        H.set("luri", vim.uri_from_bufnr(lbuf))
      end
      if o.stale then
        -- (the folder of the address's head under the working folder, as the one-line snippet made it before: 'autochdir'
        -- would change into it if the rename were made with 'autochdir' on)
        vim.fn.mkdir(cwd .. "/jupynvim:/stub" .. vim.fn.fnamemodify(H.NB.get(buf).path, ":h"), "p")
        vim.cmd.cd(vim.fn.fnameescape(cwd))
      end
      H.set("before", state22(buf))
      -- the events of a buffer that is renamed, made and wiped: none may reach a user's autocmd
      local bufevents = {}
      H.set("bufevents", bufevents)
      vim.api.nvim_create_autocmd({ "BufFilePre", "BufFilePost", "BufNew", "BufAdd", "BufDelete", "BufUnload", "BufWipeout",
                                    "BufCreate", "BufHidden", "BufNewFile", "BufReadPost", "FileType", "DirChanged" }, {
        group = vim.api.nvim_create_augroup("save_spec_bufevents22", { clear = true }),
        callback = function(a) bufevents[a.event] = (bufevents[a.event] or 0) + 1 end,
      })
      vim.cmd(o.wall and "wall" or "write")
      H.wait(function() return false end, 400)
      H.set("after", state22(buf))
      H.set("jfolder", vim.fn.isdirectory(cwd .. "/jupynvim:") == 1)
      H.set("modified", vim.bo[buf].modified)
      H.set("later", vim.g.later)
      H.set("renamed_left", next(H.J._renamed) ~= nil)
      H.set("uri_after", vim.uri_from_bufnr(buf))
      if lbuf then H.set("lmodified", vim.bo[lbuf].modified) end
    end,
    verify = function(R, V)
      local P = label .. ": "
      local b, a = R.set.before or {}, R.set.after or {}
      V.chk(P .. "the buffer has its name " .. tostring(R.set.name) .. " again, in full and as it is shown",
            a.name == R.set.name and R.set.name == R.set.nbpath and a.shown == b.shown, V.dump({ R.set.name, a.name, b.shown, a.shown }))
      V.chk(P .. "the buffer list is as before (no buffer is named by the address, none is left over, the count is the same)",
            vim.deep_equal(b.bufs, a.bufs), V.dump({ b.bufs, a.bufs }))
      local named = false
      for _, e in ipairs(a.bufs or {}) do if tostring(e[2]):find("^jupynvim://") then named = true end end
      V.chk(P .. "no buffer is named by an address", not named)
      V.chk(P .. "each window's buffer and alternate file are as before", vim.deep_equal(b.wins, a.wins), V.dump({ b.wins, a.wins }))
      V.chk(P .. "'autochdir', 'eventignore' and the working folder are as before",
            a.autochdir == b.autochdir and a.eventignore == b.eventignore and a.cwd == b.cwd, V.dump({ b, a }))
      V.chk(P .. ":file says no [Not edited]", a.not_edited == false, V.dump(a.not_edited))
      V.chk(P .. "no buffer event (a rename, a new or a wiped buffer, a new file type) and no change of folder reached an autocmd",
            next(R.set.bufevents or {}) == nil, V.dump(R.set.bufevents))
      V.chk(P .. (o.stale and "the jupynvim: folder that was there stays" or "no jupynvim: folder under the window's folder"),
            R.set.jfolder == (o.stale == true))
      V.chk(P .. "no notebook is left in the table of the renamed (init.lua M._renamed)", R.set.renamed_left == false)
      V.chk(P .. "vim.uri_from_bufnr(buf) is the file URI after the save", R.set.uri_after == R.set.uri and tostring(R.set.uri):find("^file://") ~= nil,
            V.dump({ R.set.uri, R.set.uri_after }))
      -- what the hooks were given for the language servers' sake: the file URI, and the buffer back from it
      local hooks = R.set.hooks or {}
      local want_events = o.with_local and 4 or 2
      local ok = #hooks >= (o.raise and 1 or want_events)
      for _, h in ipairs(hooks) do
        local want_uri = h.buf == R.set.buf and R.set.uri or R.set.luri
        if h.uri ~= want_uri or h.uri0 ~= want_uri or h.back ~= h.buf then ok = false end
      end
      V.chk(P .. "inside every hook vim.uri_from_bufnr(buf) and (0) are the file URI and vim.uri_to_bufnr(uri) is the buffer",
            ok, V.dump(hooks))
      local errors = V.level_notes(R, vim.log.levels.ERROR)
      if o.raise then
        local boom = 0
        for _, n in ipairs(errors) do if tostring(n[1]):find("boom in a hook", 1, true) then boom = boom + 1 end end
        V.chk(P .. "the hook's error is said once at ERROR and the notebook is saved", boom == 1 and R.set.modified == false, V.dump({ R.notes, R.set.modified }))
      else
        V.chk(P .. "nothing said at WARN or ERROR, the notebook is saved and the hook defined after the folder hooks ran",
              #V.level_notes(R, vim.log.levels.WARN) == 0 and R.set.modified == false and R.set.later >= 1, V.dump({ R.notes, R.set.modified, R.set.later }))
      end
      if o.with_local then
        local d = V.disk(R.set.lpath)
        V.chk(P .. "the local notebook was written too, under its own name",
              R.set.lmodified == false and d.c3 == "z=3 \nprint(z)" and R.set.lname:find("loc.ipynb", 1, true) ~= nil, V.dump({ R.set.lmodified, d, R.set.lname }))
        local lh = {}
        for _, h in ipairs(hooks) do if h.buf == R.set.lbuf then lh[#lh + 1] = h end end
        local lok = #lh == 2
        for _, h in ipairs(lh) do if h.get0 ~= R.set.lname or h.get ~= R.set.lname then lok = false end end
        V.chk(P .. "the local notebook's hooks read its own path", lok, V.dump(lh))
      end
    end,
  })
end

-- W24: BufWritePre and BufWritePost, a remote notebook and a local one, both cell modes
for _, place in ipairs({ "real", "blocker", "local" }) do
  for _, mode in ipairs({ "command", "edit" }) do
    local label = ("W24 what a hook reads for %s, %s mode"):format(PLACE_LABEL22[place], mode)
    case(label, {
      run = function(H)
        local buf, disk_path = open22(H, place, mode)
        local log = {}
        H.set("hooks", log)
        reader22(log)
        H.set("buf", buf)
        H.set("name", vim.api.nvim_buf_get_name(buf))
        H.set("nbpath", H.NB.get(buf).path)
        -- (what % is for the buffer outside an event: the name as the window's folder shortens it)
        H.set("pct0", vim.fn.expand("%"))
        if mode == "edit" then
          local r = H.cell_rows(buf).c3.start
          vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z=3 " })
        end
        vim.cmd("write")
        H.wait(function() return false end, 400)
        H.set("name_after", vim.api.nvim_buf_get_name(buf))
        H.set("modified", vim.bo[buf].modified)
      end,
      verify = function(R, V)
        local P = label .. ": "
        local hooks = R.set.hooks or {}
        local want = place == "local" and R.set.name or ("jupynvim://stub" .. tostring(R.set.nbpath))
        V.chk(P .. "BufWritePre then BufWritePost, once each, for the notebook",
              #hooks == 2 and hooks[1].event == "BufWritePre" and hooks[2].event == "BufWritePost"
              and hooks[1].buf == R.set.buf and hooks[2].buf == R.set.buf, V.dump(hooks))
        local function rp(x) return vim.uv.fs_realpath(x) or x end
        for _, h in ipairs(hooks) do
          local ok
          if place == "local" then
            -- (a notebook of this machine: its own name; % as the window's folder shortens it, <afile> as the event gives it)
            ok = h.pct == R.set.pct0 and rp(h.pctp) == rp(want) and h.get0 == want and h.get == want and h.bufname == R.set.pct0
              and rp(h.afile) == rp(want) and rp(h.amatch) == rp(want) and rp(h.file) == rp(want) and rp(h.match) == rp(want)
          else
            ok = h.pct == want and h.get0 == want and h.get == want and h.bufname == want and h.afile == want and h.amatch == want
              and h.file == want and h.match == want
          end
          V.chk(("%s%s: expand('%%'), nvim_buf_get_name(0), nvim_buf_get_name(buf), bufname('%%'), <afile>, <amatch> and the event's file and match are %s")
                  :format(P, h.event, want), ok, V.dump({ h, want, R.set.pct0 }))
        end
        V.chk(P .. "the buffer has its name again and is saved", R.set.name_after == R.set.name and R.set.modified == false,
              V.dump({ R.set.name, R.set.name_after, R.set.modified }))
        V.chk(P .. "nothing said at WARN or ERROR", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
      end,
    })
  end
end

-- W23 the name a notebook has is the name it was given, as it is shown (`%`, bufname()): a path of a remote that has a
-- symlink of this machine in it (the temp folder or the var folder of a Mac) is shown as it was given, and the window
-- puts the same string back, not the full name Neovim made of it. (A notebook of this machine given the alias of a remote, the window run
-- by hand: the save of such a notebook is the backend's, the window is the same.)
for _, rel in ipairs({ false, true }) do
  local label = "W23 the name a notebook was given stays, its path has a symlink in it" .. (rel and ", a name relative to the working folder" or "")
  case(label, {
    run = function(H)
      local real = H.dir .. "/real"
      vim.fn.mkdir(real, "p")
      vim.fn.mkdir(H.dir .. "/cwd", "p")
      vim.uv.fs_symlink(real, H.dir .. "/lnk")
      H.nb(nil, "real/nb")
      vim.cmd.cd(vim.fn.fnameescape(rel and H.dir or (H.dir .. "/cwd")))
      local buf = H.open(H.dir .. "/lnk/nb.ipynb")
      local nb = H.NB.get(buf)
      local function now() return { shown = vim.fn.bufname(buf), full = vim.api.nvim_buf_get_name(buf), pct = vim.fn.expand("%") } end
      H.set("before", now())
      nb.alias = "stub"
      local inside
      H.J._around_save_event(buf, function()
        inside = now()
        return true
      end)
      nb.alias = nil
      H.set("inside", inside)
      H.set("after", now())
    end,
    verify = function(R, V)
      local P = label .. ": "
      local b, a, i = R.set.before or {}, R.set.after or {}, R.set.inside or {}
      V.chk(P .. "the notebook is shown by the path with the symlink and named in full by the path it leads to",
            tostring(b.shown):find("lnk/nb.ipynb", 1, true) ~= nil and tostring(b.full):find("/real/nb.ipynb", 1, true) ~= nil, V.dump(b))
      V.chk(P .. "inside the window the buffer is named by the address", tostring(i.full):find("^jupynvim://stub/") ~= nil, V.dump(i))
      V.chk(P .. "after it bufname(), `%` and the full name are as before", vim.deep_equal(a, b), V.dump({ b, a }))
    end,
  })
end

-- W23 what runs on the event loop while a hook waits (a sync formatter waits for its process): the plugin's own code
-- goes by the notebook's own name, never by the address the events give it
-- a language server that attaches to the notebook then stays attached (the guard against local servers on a
-- jupynvim:// buffer reads the name), and the file URI it is opened with is the notebook's
case("W23 a language server that attaches while a hook waits stays attached, on a remote notebook", {
  run = function(H)
    local log = H.dir .. "/late.log"
    local caps = { textDocumentSync = { openClose = true, change = 2 } }
    local cmd = { "python3", "-I", FAKE, "--log", log, "--caps", vim.json.encode(caps), "--name", "latefake", "--edits" }
    local buf = remote_child(H, "R.ipynb")
    -- (started by hand and attached by hand: nothing attaches it to the notebook by itself)
    local id = vim.lsp.start({ name = "latefake", cmd = cmd, root_dir = H.dir }, { attach = false })
    H.set("started", id ~= nil)
    H.wait(function()
      local c = id and vim.lsp.get_client_by_id(id)
      return c ~= nil and c.initialized
    end, 8000)
    H.set("log", log)
    H.set("uri", vim.uri_from_bufnr(buf))
    vim.api.nvim_create_autocmd("BufWritePre", {
      group = vim.api.nvim_create_augroup("save_spec_late22", { clear = true }), pattern = "*",
      callback = function(a)
        if a.buf ~= buf then return end
        vim.defer_fn(function() vim.lsp.buf_attach_client(buf, id) end, 50)
        vim.wait(700)
      end,
    })
    vim.cmd("write")
    H.wait(function() return false end, 500)
    H.set("attached", id ~= nil and vim.lsp.buf_is_attached(buf, id))
    H.set("modified", vim.bo[buf].modified)
    -- (one more save with the server attached: it attached while the notebook went by its address, which it must not
    -- keep as the notebook's name)
    vim.api.nvim_del_augroup_by_name("save_spec_late22")
    vim.cmd("write")
    H.wait(function() return false end, 500)
    H.set("modified2", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local P = "W23 a language server attaches while a hook waits, a remote notebook: "
    V.chk(P .. "the server started", R.set.started == true)
    V.chk(P .. "it is attached to the notebook after the save", R.set.attached == true, tostring(R.set.attached))
    local opened = V.received(R.set.log, "textDocument/didOpen")
    V.chk(P .. "it was opened with the notebook's file URI " .. tostring(R.set.uri),
          #opened >= 1 and opened[1].params.textDocument.uri == R.set.uri, V.dump(opened[1]))
    V.chk(P .. "it was not closed again", V.count(R.set.log, "textDocument/didClose") == 0)
    V.chk(P .. "it was opened once, across this save and the next", #opened == 1, V.dump(opened))
    V.chk(P .. "saved, nothing said at WARN or ERROR", R.set.modified == false and R.set.modified2 == false
          and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ R.set.modified, R.set.modified2, R.notes }))
  end,
})

-- the walk for the root of a server's project from a remote notebook (lsp/root.lua) that runs while a hook waits
-- starts from the folder of the notebook's own path
case("W23 the root of a project found while a hook waits is the notebook's own folder, on a remote notebook", {
  run = function(H)
    local buf, rhome = remote_child(H, "R.ipynb")
    vim.fn.mkdir(rhome .. "/.git", "p")
    local RT = require("jupynvim.lsp.root")
    local function find()
      local got
      RT.find(buf, "rootfake", { root_markers = { ".git" } }, function(r) got = r or false end)
      H.wait(function() return got ~= nil end, 5000)
      return got
    end
    H.set("rhome", rhome)
    H.set("outside", find())
    local inside
    vim.api.nvim_create_autocmd("BufWritePre", {
      group = vim.api.nvim_create_augroup("save_spec_root22", { clear = true }), pattern = "*",
      callback = function(a) if a.buf == buf then inside = find() end end,
    })
    vim.cmd("write")
    H.set("inside", inside)
    H.set("modified", vim.bo[buf].modified)
  end,
  verify = function(R, V)
    local P = "W23 a root walk while a hook waits, a remote notebook: "
    local function rp(x) return x and (vim.uv.fs_realpath(x) or x) or x end
    V.chk(P .. "outside the event the root is the notebook's folder", rp(R.set.outside) == rp(R.set.rhome), V.dump({ R.set.outside, R.set.rhome }))
    V.chk(P .. "inside the event it is the same", R.set.inside ~= nil and rp(R.set.inside) == rp(R.set.outside), V.dump({ R.set.inside, R.set.outside }))
  end,
})

-- diagnostics a server gives while a hook waits (a sync formatter waits for its process, the user typed just before
-- :w) land on the notebook: pushed (publishDiagnostics) or the answer to the pull a change of the hook makes, Neovim
-- finds the buffer of the URI they name (the notebook's file URI, a cell's URI in notebook mode), never the buffer of
-- that file the rename leaves while the notebook goes by its address
for _, how in ipairs({ "pushed", "pulled" }) do
  for _, mode in ipairs({ "text", "notebook" }) do
    case("W23 diagnostics a server gives while a hook waits land on the notebook, a remote notebook [" .. how .. ", " .. mode .. " mode]", {
      run = function(H)
        local name, log, buf
        if how == "pushed" then
          name, log = H.fake(mode, { "--save" })
          buf = remote_child(H, "R.ipynb")
        else
          -- (Neovim pulls from a client somebody else started whose server declares diagnosticProvider; the plugin's
          -- own clients announce no pull)
          buf = remote_child(H, "R.ipynb")
          name, log = "pullfake23", H.dir .. "/pullfake23.log"
          local caps = { textDocumentSync = { openClose = true, change = 2 },
                         diagnosticProvider = { interFileDependencies = false, workspaceDiagnostics = false } }
          if mode == "notebook" then caps.notebookDocumentSync = { notebookSelector = SEL_PY, save = true } end
          vim.lsp.start({ name = name, cmd = { "python3", "-I", FAKE, "--log", log, "--caps", vim.json.encode(caps), "--name", name },
                          root_dir = H.dir }, { bufnr = buf })
        end
        local c = H.client(buf, name)
        H.set("attached", c ~= nil)
        local uri = vim.uri_from_bufnr(buf)
        local target = uri
        if mode == "notebook" then
          -- (the URI of the first code cell, as the notebook's open gave it)
          target = nil
          local f = io.open(log)
          for line in (f and f:read("*a") or ""):gmatch("[^\n]+") do
            local ok, rec = pcall(vim.json.decode, line)
            local m = ok and type(rec) == "table" and rec.msg
            if type(m) == "table" and m.method == "notebookDocument/didOpen" then target = m.params.cellTextDocuments[1].uri end
          end
          if f then f:close() end
        end
        H.set("target", target)
        H.set("nbufs", #vim.api.nvim_list_bufs())
        local diag = { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } }, severity = 1,
                       message = "given while a hook waits", source = "w23" }
        vim.api.nvim_create_autocmd("BufWritePre", {
          group = vim.api.nvim_create_augroup("save_spec_diag23", { clear = true }), pattern = "*",
          callback = function(a)
            if a.buf ~= buf or not c then return end
            if how == "pushed" then
              c:request("fake/publish", { uri = target, diagnostics = { diag } }, function() end, buf)
            else
              -- (the answer to the next pull, then a change of the first code row as a formatter makes it: Neovim pulls)
              c:request_sync("fake/setpull", { uri = target, items = { diag } }, 5000, buf)
              local lay = require("jupynvim.lsp.codeview").layout(buf)
              for r = 0, vim.api.nvim_buf_line_count(buf) - 1 do
                if lay and lay.is_code[r] then
                  local line = vim.api.nvim_buf_get_lines(buf, r, r + 1, false)[1]
                  vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { (line:gsub("=", " = ", 1)) })
                  break
                end
              end
            end
            H.set("in_hook", vim.wait(3000, function()
              for _, d in ipairs(vim.diagnostic.get(buf)) do if d.message == diag.message then return true end end
              return false
            end))
          end,
        })
        vim.cmd("write")
        H.wait(function() return false end, 500)
        local msgs = {}
        for _, d in ipairs(vim.diagnostic.get(buf)) do msgs[#msgs + 1] = { d.message, d.lnum } end
        H.set("diags", msgs)
        local others = {}
        for _, d in ipairs(vim.diagnostic.get()) do
          if d.bufnr ~= buf then
            others[#others + 1] = { d.bufnr, vim.api.nvim_buf_is_valid(d.bufnr) and vim.api.nvim_buf_get_name(d.bufnr) or "(gone)", d.message }
          end
        end
        H.set("others", others)
        H.set("nbufs_after", #vim.api.nvim_list_bufs())
        -- (the first code row: the first row of cell c1, `# saved` in text mode, where the server's edit put it)
        H.set("c1_row", (function()
          local lay = require("jupynvim.lsp.codeview").layout(buf)
          for r = 0, vim.api.nvim_buf_line_count(buf) - 1 do if lay and lay.is_code[r] then return r end end
        end)())
        H.set("modified", vim.bo[buf].modified)
      end,
      verify = function(R, V)
        local P = "W23 diagnostics given while a hook waits, a remote notebook, " .. how .. ", " .. mode .. " mode: "
        V.chk(P .. "the server is attached", R.set.attached == true and R.set.target ~= nil, V.dump({ R.set.attached, R.set.target }))
        V.chk(P .. "the diagnostic reached the notebook while the hook waited", R.set.in_hook == true, tostring(R.set.in_hook))
        local on = false
        for _, d in ipairs(R.set.diags or {}) do
          if d[1] == "given while a hook waits" and d[2] == R.set.c1_row then on = true end
        end
        V.chk(P .. "it is on the first row of cell c1 after the save", on, V.dump({ R.set.diags, R.set.c1_row }))
        V.chk(P .. "no other buffer, one that is gone included, has a diagnostic, and no buffer was made",
              #(R.set.others or {}) == 0 and R.set.nbufs_after == R.set.nbufs, V.dump({ R.set.others, R.set.nbufs, R.set.nbufs_after }))
        V.chk(P .. "saved, nothing said at WARN or ERROR", R.set.modified == false and #V.level_notes(R, vim.log.levels.WARN) == 0,
              V.dump({ R.set.modified, R.notes }))
      end,
    })
  end
end

-- ═══════════════════════════════════════════════════════════════════════════
-- W25 to W27 (T26, F24): format on :w by a text-mode server that formats like black (--fmt-black), through the
-- format document: the code is formatted in its own cells, the markdown as it was
-- ═══════════════════════════════════════════════════════════════════════════
local OUT_ONE25 = { { output_type = "stream", name = "stdout", text = "one\ntwo\n" } }
-- the shapes (cells c1.. by position) and the source each formatted cell has after black's kind of formatting
local SHAPES25 = {
  S5 = { cells = { { "markdown", "# Title" }, { "code", "x=1" }, { "markdown", "## Part two" }, { "code", "y=2" } },
         want = { c2 = "x = 1", c4 = "y = 2" } },
  S1 = { cells = { { "markdown", "# Title" }, { "code", "x = 1  \ny=2" }, { "markdown", "## Part two" }, { "code", "def f( a ):\n  return a" } },
         want = { c2 = "x = 1\ny = 2", c4 = "def f(a):\n    return a" } },
  C3 = { cells = { { "code", "import os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" }, { "code", "def f( a ):\n  return a" },
                   { "markdown", "end" } },
         want = { c1 = "import os\n\nx = 1", c3 = "def f(a):\n    return a" } },
  O = { cells = { { "markdown", "# Title" }, { "code", "x = 1  \ny=2", outputs = OUT_ONE25 }, { "markdown", "## Part two" },
                  { "code", "def f( a ):\n  return a" } },
        want = { c2 = "x = 1\ny = 2", c4 = "def f(a):\n    return a" } },
  G = { cells = { { "code", "%matplotlib inline\nimport os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" },
                  { "code", "def f( a ):\n  return a" }, { "markdown", "end" } },
        want = { c1 = "%matplotlib inline\nimport os\n\nx = 1", c3 = "def f(a):\n    return a" } },
}
local SHAPE_ORDER25 = { "S5", "S1", "C3", "O", "G" }

-- every cell of `shape` as it should be on disk after the format: the formatted ones, the others as they were
local function disk25(shape)
  local out = {}
  for i, c in ipairs(SHAPES25[shape].cells) do out["c" .. i] = SHAPES25[shape].want["c" .. i] or c[2] end
  return out
end

-- the format documents of a fake's log: the names of the didOpens whose uri is a format document's, and the notebook's own
local function fmt_opens(V, log)
  local fmt, own = {}, nil
  for _, m in ipairs(V.received(log, "textDocument/didOpen")) do
    local u = m.params.textDocument.uri
    if u:find("%.jnvfmt%-%d+%.%w+$") then fmt[#fmt + 1] = u else own = own or u end
  end
  return fmt, own
end

for _, shape in ipairs(SHAPE_ORDER25) do
  for _, how in ipairs({ "command", "edit" }) do
    local label = ("W25 format() on :w [%s, %s mode]"):format(shape, how)
    case("W25 a user BufWritePre autocmd calling vim.lsp.buf.format(), a server that formats like black [" .. shape .. ", " .. how .. " mode]", {
      run = function(H)
        local name = H.fake("text", { "--fmt-black" })
        local path = H.nb(SHAPES25[shape].cells)
        local buf = H.open(path)
        H.set("path", path)
        H.client(buf, name)
        if how == "edit" then H.CM.enter_edit(buf) end
        H.record(path, buf)
        format_hook(H, buf, function(b) vim.lsp.buf.format({ bufnr = b, timeout_ms = 4000 }) end)
        vim.cmd("write")
        H.wait(function() return false end, 300)
        H.set("mode_after", H.CM.mode(buf))
        H.set("modified", vim.bo[buf].modified)
      end,
      verify = function(R, V)
        local P = label .. " "
        local log = R.set.fake_log
        local d = V.disk(R.set.path)
        V.chk(P .. "the file holds every code row formatted in its own cell and every markdown cell as it was", vim.deep_equal(d, disk25(shape)),
              V.dump({ d, disk25(shape) }))
        local fmt, own = fmt_opens(V, log)
        V.chk(P .. "one formatting request, about a format document opened and closed around it",
              V.count(log, "textDocument/formatting") == 1 and #fmt == 1 and own ~= nil and fmt[1]:sub(1, #own) == own
              and V.order(log, { "textDocument/didOpen", "textDocument/formatting", "textDocument/didClose" }),
              V.dump({ fmt, own, V.count(log, "textDocument/formatting") }))
        V.chk(P .. "saved (not modified), in " .. how .. " mode afterwards, and nothing was said",
              R.set.modified == false and R.set.mode_after == how and #V.level_notes(R, vim.log.levels.WARN) == 0,
              V.dump({ R.set.modified, R.set.mode_after, R.notes }))
      end,
    })
  end
end

-- W26 LazyVim's way: conform with no command-line formatter for the filetype, the language server's formatting as the fallback
for _, shape in ipairs(SHAPE_ORDER25) do
  for _, how in ipairs({ "edit", "command" }) do
    local label = ("W26 conform's LSP fallback [%s, %s mode]"):format(shape, how)
    case("W26 LazyVim's way: conform with no command-line formatter, the language server's formatting as the fallback [" .. shape .. ", " .. how .. " mode]", {
      run = function(H)
        H.conform({ formatters_by_ft = { python = {} } })
        local name = H.fake("text", { "--fmt-black" })
        local path = H.nb(SHAPES25[shape].cells)
        local buf = H.open(path)
        H.set("path", path)
        H.client(buf, name)
        if how == "edit" then H.CM.enter_edit(buf) end
        lazyvim_hook(buf)
        vim.cmd("write")
        H.wait(function() return false end, 300)
        H.set("modified", vim.bo[buf].modified)
        H.set("mode_after", H.CM.mode(buf))
      end,
      verify = function(R, V)
        local P = label .. " "
        local log = R.set.fake_log
        local d = V.disk(R.set.path)
        V.chk(P .. "the file holds every code row formatted in its own cell and every markdown cell as it was", vim.deep_equal(d, disk25(shape)),
              V.dump({ d, disk25(shape) }))
        local fmt = fmt_opens(V, log)
        V.chk(P .. "the server was asked once, about a format document", V.count(log, "textDocument/formatting") == 1 and #fmt == 1,
              V.dump({ fmt, V.count(log, "textDocument/formatting") }))
        V.chk(P .. "saved, in " .. how .. " mode afterwards, and nothing said",
              R.set.modified == false and R.set.mode_after == how and #V.level_notes(R, vim.log.levels.WARN) == 0,
              V.dump({ R.set.modified, R.set.mode_after, R.notes }))
      end,
    })
  end
end

-- W25 and W26 on the lag axis: a cell is run after the server read the notebook (its output rows are rows the server never saw),
-- then :w formats. The format document is made from the rows now, so the code lands in its own cells
local O25 = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
local LAG_AT25 = { S5 = 2, S1 = 2, C3 = 1 } -- the first code cell of each shape
local function run_a_cell25(H, buf, shape)
  local n0 = #vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  O25.arrive_now(buf, LAG_AT25[shape], "line a\nline b\nline c\nline d\n")
  local rows = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  H.set("grew", #rows > n0)
end
for _, spec in ipairs({ { "W25", "S5" }, { "W25", "C3" }, { "W26", "S1" }, { "W26", "C3" } }) do
  local which, shape = spec[1], spec[2]
  for _, how in ipairs({ "command", "edit" }) do
    local label = ("%s format() on :w after a cell was run [%s, %s mode]"):format(which, shape, how)
    case(which .. " " .. (which == "W25" and "a user BufWritePre autocmd calling vim.lsp.buf.format()" or "LazyVim's way, the language server's formatting as the fallback")
         .. " after a cell was run [" .. shape .. ", " .. how .. " mode]", {
      run = function(H)
        if which == "W26" then H.conform({ formatters_by_ft = { python = {} } }) end
        local name = H.fake("text", { "--fmt-black" })
        local path = H.nb(SHAPES25[shape].cells)
        local buf = H.open(path)
        H.set("path", path)
        H.client(buf, name)
        run_a_cell25(H, buf, shape)
        if how == "edit" then H.CM.enter_edit(buf) end
        if which == "W25" then
          H.record(path, buf)
          format_hook(H, buf, function(b) vim.lsp.buf.format({ bufnr = b, timeout_ms = 4000 }) end)
        else
          lazyvim_hook(buf)
        end
        vim.cmd("write")
        H.wait(function() return false end, 300)
        H.set("modified", vim.bo[buf].modified)
        H.set("mode_after", H.CM.mode(buf))
        H.set("rows_after", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      end,
      verify = function(R, V)
        local P = label .. " "
        local log = R.set.fake_log
        local d = V.disk(R.set.path)
        V.chk(P .. "the output rows arrived after the server read the notebook (precondition)", R.set.grew == true)
        V.chk(P .. "the file holds every code row formatted in its own cell and every markdown cell as it was", vim.deep_equal(d, disk25(shape)),
              V.dump({ d, disk25(shape) }))
        local fmt, own = fmt_opens(V, log)
        V.chk(P .. "one formatting request, about a format document opened and closed around it",
              V.count(log, "textDocument/formatting") == 1 and #fmt == 1 and own ~= nil and fmt[1]:sub(1, #own) == own
              and V.order(log, { "textDocument/didOpen", "textDocument/formatting", "textDocument/didClose" }),
              V.dump({ fmt, own, V.count(log, "textDocument/formatting") }))
        V.chk(P .. "the output rows the run drew are still there",
              vim.tbl_contains(vim.tbl_map(vim.trim, R.set.rows_after or {}), "line a") and vim.tbl_contains(vim.tbl_map(vim.trim, R.set.rows_after or {}), "line d"),
              V.dump(R.set.rows_after))
        V.chk(P .. "saved (not modified), in " .. how .. " mode afterwards, and nothing was said",
              R.set.modified == false and R.set.mode_after == how and #V.level_notes(R, vim.log.levels.WARN) == 0,
              V.dump({ R.set.modified, R.set.mode_after, R.notes }))
      end,
    })
  end
end

-- W27 a notebook on a remote
for _, shape in ipairs({ "S5", "C3" }) do
  case("W27 a notebook on a remote: a BufWritePre autocmd calling vim.lsp.buf.format(), a server that formats like black [" .. shape .. "]", {
    run = function(H)
      local name = H.fake("text", { "--fmt-black" })
      local buf, rhome = remote_child(H, "R.ipynb", SHAPES25[shape].cells)
      H.set("path", rhome .. "/R.ipynb")
      H.set("attached", H.client(buf, name) ~= nil)
      format_hook(H, buf, function(b) vim.lsp.buf.format({ bufnr = b, timeout_ms = 4000 }) end)
      vim.cmd("write")
      H.wait(function() return false end, 600)
      H.set("modified", vim.bo[buf].modified)
    end,
    verify = function(R, V)
      local P = "W27 remote notebook, format() on :w [" .. shape .. "] "
      local log = R.set.fake_log
      local d = V.disk(R.set.path)
      V.chk(P .. "the notebook on the remote holds every code row formatted in its own cell and every markdown cell as it was",
            R.set.attached == true and vim.deep_equal(d, disk25(shape)), V.dump({ R.set.attached, d, disk25(shape) }))
      local fmt, own = fmt_opens(V, log)
      V.chk(P .. "the format document is named by the URI the server holds for the notebook plus .jnvfmt-<n>.py",
            #fmt == 1 and own ~= nil and fmt[1]:sub(1, #own) == own
            and fmt[1]:sub(#own + 1):find("^%.jnvfmt%-%d+%.py$") ~= nil, V.dump({ own, fmt }))
      V.chk(P .. "saved and nothing said", R.set.modified == false and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ R.set.modified, R.notes }))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- W10 to W15: what a save hook changes in a notebook (the source rows of code cells and no other)
-- ═══════════════════════════════════════════════════════════════════════════
-- The notebook of these cases: c1 code (a row with trailing spaces) with an output whose rows end in spaces, c2
-- markdown (a hard break: two spaces), c3 code. The buffer's rows, with the 1-based rows that are source of a code cell.
local OUT_SEP, CELL_SEP = "# %%[jupynvim:out]", "# %%[jupynvim:cell-sep]"
local SRC17 = {
  { "code", "x = 1  \ny=2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "out one  \nout two  \n" } } },
  { "markdown", "line one  \nline two", id = "c2" },
  { "code", "z = 3\nprint(z)  ", id = "c3" },
}
local ROWS17 = { "x = 1  ", "y=2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)  " }
local CODE17 = { [1] = true, [2] = true, [10] = true, [11] = true }
local DROPPED17 = "jupynvim: a save hook changed rows outside the code cells; that change was not applied"
local MODES17 = { "edit", "command" }

-- `rows` with `fn` applied to the code rows of ROWS17 (the others as they are)
local function on_code17(rows, fn)
  local out = {}
  for i, l in ipairs(rows) do out[i] = CODE17[i] and fn(l, i) or l end
  return out
end
local function trim17(l) return (l:gsub("%s+$", "")) end

local function rows_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end

-- the child: the notebook of `cells` (SRC17) open, in cell mode `mode`
local function open17(H, mode, cells, name)
  local path = H.nb(cells or SRC17, name)
  local buf = H.open(path)
  if mode == "edit" then H.CM.enter_edit(buf) end
  H.set("path", path)
  H.set("buf", buf)
  H.set("mode_before", H.CM.mode(buf))
  H.set("before", rows_of(buf))
  H.set("log", require("jupynvim.log").path())
  return buf, path
end

-- the child: a real :w, and what came of it
local function save17(H, buf, cmd)
  H.set("messages_pre", vim.fn.execute("messages"))
  H.set("report_before", vim.go.report)
  local ok, err = pcall(vim.cmd, cmd or "write")
  H.wait(function() return false end, 300)
  H.set("ok", ok)
  H.set("err", (not ok) and tostring(err) or nil)
  H.set("after", rows_of(buf))
  H.set("mode_after", H.CM.mode(buf))
  H.set("modifiable_after", vim.bo[buf].modifiable)
  H.set("modified", vim.bo[buf].modified)
  H.set("messages", vim.fn.execute("messages"))
  H.set("report_after", vim.go.report)
end

-- a hook (a Lua callback) of `event` for buffer `buf`
local function hook17(buf, event, fn)
  vim.api.nvim_create_autocmd(event, {
    group = vim.api.nvim_create_augroup("save_spec_h17_" .. event, { clear = true }), pattern = "*",
    callback = function(a)
      if a.buf == buf then fn(a) end
    end,
  })
end

-- a hook of `event` that is a Vimscript command (the way a user's init file writes one), for every buffer
local function vimhook17(event, cmd)
  vim.api.nvim_create_autocmd(event, {
    group = vim.api.nvim_create_augroup("save_spec_v17_" .. event, { clear = true }), pattern = "*", command = cmd,
  })
end

-- the parent: Lua patterns of Neovim's own line-count reports ('report'), in the wording of this Neovim and its
-- locale: what :s ("4 substitutions on 4 lines"), a reindent ("3 lines to indent... ", "4 lines indented ") and a
-- removal of rows ("4 fewer lines") say, each run on a scratch buffer of this process, the counts as any count
local REPORTS17
local function report_pats17()
  if REPORTS17 then return REPORTS17 end
  REPORTS17 = {}
  local seen = {}
  local b = vim.api.nvim_create_buf(false, true)
  local report = vim.go.report
  vim.go.report = 0
  vim.api.nvim_buf_call(b, function()
    vim.bo[b].indentexpr = "4"
    for _, n in ipairs({ 3, 5, 11, 21 }) do
      for _, cmd in ipairs({ [[keeppatterns %s/\s\+$//e]], "normal! gg=G", "2,$d" }) do
        local rows = {}
        for i = 1, n + 1 do rows[i] = "r" .. i .. "  " end
        vim.api.nvim_buf_set_lines(b, 0, -1, false, rows)
        -- (execute(): the command's messages, not shown)
        for _, line in ipairs(vim.split(vim.fn.execute(cmd), "\n", { trimempty = true })) do
          local pat = "^%s*" .. vim.pesc(vim.trim(line)):gsub("%d+", "%%d+") .. "%s*$"
          if line:find("%d") and not seen[pat] then
            seen[pat] = true
            REPORTS17[#REPORTS17 + 1] = pat
          end
        end
      end
    end
  end)
  vim.go.report = report
  vim.api.nvim_buf_delete(b, { force = true })
  return REPORTS17
end

-- the parent: the lines of :messages the save of a case added (save17), and those of them that are a line-count report
local function save_messages17(set)
  local pre, all = set.messages_pre or "", set.messages or ""
  local new = all:sub(1, #pre) == pre and all:sub(#pre + 1) or all
  return vim.split(new, "\n", { trimempty = true })
end
local function reports17(set)
  local out = {}
  for _, line in ipairs(save_messages17(set)) do
    for _, pat in ipairs(report_pats17()) do
      if line:find(pat) then
        out[#out + 1] = line
        break
      end
    end
  end
  return out
end

-- the parent: a hook's work on the rows of a notebook gave no line-count report (it would count the rows outside the
-- code cells the guard put back), and 'report' is back to its value after the save
local function no_report17(P, R, V)
  local set = R.set
  V.chk(P .. "the save gives no line-count report of the hook (:messages)", #report_pats17() >= 3 and #reports17(set) == 0,
        V.dump({ reports17(set), save_messages17(set) }))
  V.chk(P .. "'report' is back to its value after the save", set.report_after ~= nil and set.report_after == set.report_before,
        V.dump({ set.report_before, set.report_after }))
end

-- the parent: what a case of these checks must show: want = { mode, rows, disk, warns, before }
local function check17(P, R, V, want)
  local set = R.set
  V.chk(P .. "the notebook opened with the rows the case expects, in the cell mode it names",
        vim.deep_equal(set.before, want.before or ROWS17) and set.mode_before == want.mode, V.dump({ set.mode_before, set.before }))
  V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
  V.chk(P .. "the code rows are what the hook made of them and every other row (markdown, separator, output) is as it was",
        vim.deep_equal(set.after, want.rows), V.dump(set.after))
  local said = V.level_notes(R, vim.log.levels.WARN)
  local right = #said == (want.warns or 0)
  for _, n in ipairs(said) do
    if want.warns then right = right and n[2] == vim.log.levels.WARN and n[1] == DROPPED17 end
  end
  V.chk(P .. (want.warns and "the save says the dropped change once, at WARN, and nothing else" or "no ERROR or WARN is said"),
        right, V.dump(R.notes))
  V.chk(P .. "no E-number in :messages", not (set.messages or ""):find("E%d+:"), V.dump(set.messages))
  V.chk(P .. "the cell mode and the buffer's 'modifiable' are what they were",
        set.mode_after == want.mode and set.modifiable_after == (want.mode == "edit"), V.dump({ set.mode_after, set.modifiable_after }))
  V.chk(P .. "the buffer is saved", set.modified == false, tostring(set.modified))
  no_report17(P, R, V)
  if want.disk then
    local d = V.disk(set.path)
    V.chk(P .. "the .ipynb holds the code cells as the hook made them and the markdown cell as it was",
          vim.deep_equal(d, want.disk), V.dump(d))
  end
end

local function disk_json(V, path)
  local f = io.open(path)
  local t = f and f:read("*a") or ""
  if f then f:close() end
  local ok, j = pcall(vim.json.decode, t)
  return ok and j or nil
end

-- the output text of cell `id` of the .ipynb, joined
local function out_text17(j, id)
  for _, c in ipairs(j and j.cells or {}) do
    if c.id == id and c.outputs and c.outputs[1] then
      local t = c.outputs[1].text
      return type(t) == "table" and table.concat(t) or t
    end
  end
end

-- ── W10 a trailing-whitespace hook in Vimscript ──
for _, mode in ipairs(MODES17) do
  case("W10 BufWritePre * %s/\\s\\+$//e [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      vimhook17("BufWritePre", [[%s/\s\+$//e]])
      save17(H, buf)
    end,
    verify = function(R, V)
      local P = "W10 " .. mode .. " mode: "
      check17(P, R, V, {
        mode = mode, rows = on_code17(ROWS17, trim17),
        disk = { c1 = "x = 1\ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" },
      })
      local j = disk_json(V, R.set.path)
      V.chk(P .. "the output of c1 in the .ipynb keeps its trailing spaces", out_text17(j, "c1") == "out one  \nout two  \n", V.dump(out_text17(j, "c1")))
    end,
  })
end

-- ── W10 the same hook as the snippets of the whitespace plugins: a function in a BufWritePre autocmd ──
for _, mode in ipairs(MODES17) do
  case("W10 a Lua BufWritePre hook that strips trailing whitespace row by row (MiniTrailspace.trim, vim-better-whitespace) [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      -- (the shape of MiniTrailspace.trim(): the pattern per row, on the whole buffer, the cursor kept)
      hook17(buf, "BufWritePre", function()
        local view = vim.fn.winsaveview()
        vim.cmd([[keeppatterns %s/\s\+$//e]])
        vim.fn.winrestview(view)
      end)
      save17(H, buf)
    end,
    verify = function(R, V)
      check17("W10 Lua strip " .. mode .. " mode: ", R, V, {
        mode = mode, rows = on_code17(ROWS17, trim17),
        disk = { c1 = "x = 1\ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" },
      })
    end,
  })
end

-- ── W10 vim-better-whitespace's shape: a Vimscript function, a range, silent!, the position saved with getpos ──
for _, mode in ipairs(MODES17) do
  case("W10 a Vimscript function stripping the range (the shape of vim-better-whitespace's strip on save) [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      vim.cmd([[
        function! SaveSpecStrip(line1, line2) abort
          let l:s = @/
          let l:pos = getpos('.')
          silent! execute ':' . a:line1 . ',' . a:line2 . 's/\s\+$//e'
          let @/ = l:s
          call setpos('.', l:pos)
        endfunction
      ]])
      vimhook17("BufWritePre", "call SaveSpecStrip(1, line('$'))")
      save17(H, buf)
    end,
    verify = function(R, V)
      check17("W10 Vimscript strip " .. mode .. " mode: ", R, V, {
        mode = mode, rows = on_code17(ROWS17, trim17),
        disk = { c1 = "x = 1\ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" },
      })
    end,
  })
end

-- ── W11 a hook that sets rows with nvim_buf_set_lines or setline ──
for _, mode in ipairs(MODES17) do
  case("W11 nvim_buf_set_lines: a code row changed, a row added in c3 and one in c2 [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      hook17(buf, "BufWritePre", function()
        local new = {}
        for _, l in ipairs(rows_of(buf)) do
          new[#new + 1] = l == "y=2" and "y = 2" or l
          if l == "z = 3" then new[#new + 1] = "z2 = 33" end -- inside c3
          if l == "line one  " then new[#new + 1] = "added in c2" end -- inside c2
        end
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, new)
      end)
      save17(H, buf)
    end,
    verify = function(R, V)
      local want = { "x = 1  ", "y = 2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP,
                     "z = 3", "z2 = 33", "print(z)  " }
      check17("W11 set_lines " .. mode .. " mode: ", R, V, {
        mode = mode, rows = want,
        disk = { c1 = "x = 1  \ny = 2", c2 = "line one  \nline two", c3 = "z = 3\nz2 = 33\nprint(z)  " },
      })
    end,
  })
end

for _, mode in ipairs(MODES17) do
  case("W11 setline: a code row changed, rows outside the code cells written to [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      hook17(buf, "BufWritePre", function()
        vim.fn.setline(2, "y = 2") -- code
        vim.fn.setline(5, "  out two!") -- an output row
        vim.fn.setline(8, "line two!") -- a markdown row
        vim.fn.setline(9, "# a separator, rewritten") -- a separator row
      end)
      save17(H, buf)
    end,
    verify = function(R, V)
      check17("W11 setline " .. mode .. " mode: ", R, V, {
        mode = mode, rows = on_code17(ROWS17, function(l, i) return i == 2 and "y = 2" or l end),
        disk = { c1 = "x = 1  \ny = 2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)  " },
      })
    end,
  })
end

for _, mode in ipairs(MODES17) do
  case("W11 rows taken away: a markdown row and an output row put back, a code row's removal kept [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      hook17(buf, "BufWritePre", function()
        vim.api.nvim_buf_set_lines(buf, 9, 10, false, {}) -- z = 3 (c3's first code row)
        vim.api.nvim_buf_set_lines(buf, 6, 7, false, {}) -- line one (a markdown row)
        vim.api.nvim_buf_set_lines(buf, 3, 4, false, {}) -- out one (an output row)
      end)
      save17(H, buf)
    end,
    verify = function(R, V)
      local want = {}
      for i, l in ipairs(ROWS17) do
        if i ~= 10 then want[#want + 1] = l end
      end
      check17("W11 rows taken away " .. mode .. " mode: ", R, V, {
        mode = mode, rows = want,
        disk = { c1 = "x = 1  \ny=2", c2 = "line one  \nline two", c3 = "print(z)  " },
      })
    end,
  })
end

-- ── W11b a hunk that mixes a code row and rows outside the code cells ──
for _, mode in ipairs(MODES17) do
  case("W11b one hunk of code and other rows: put back, said once; another hunk kept [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      hook17(buf, "BufWritePre", function()
        -- c3's last row trimmed (code: kept); rows 2 to 7 (y=2, the output, the separator, c2's first row) replaced by two rows
        vim.api.nvim_buf_set_lines(buf, 10, 11, false, { "print(z)" })
        vim.api.nvim_buf_set_lines(buf, 1, 7, false, { "y = 2", "row put in c2" })
      end)
      save17(H, buf)
    end,
    verify = function(R, V)
      check17("W11b " .. mode .. " mode: ", R, V, {
        mode = mode, warns = 1,
        rows = on_code17(ROWS17, function(l, i) return i == 11 and "print(z)" or l end),
        disk = { c1 = "x = 1  \ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" },
      })
    end,
  })
end

-- ── W12 normal! gg=G and retab ──
for _, mode in ipairs(MODES17) do
  case("W12 BufWritePre * normal! gg=G (indentexpr=4) [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      vim.bo[buf].indentexpr = "4"
      vimhook17("BufWritePre", "normal! gg=G")
      save17(H, buf)
    end,
    verify = function(R, V)
      check17("W12 gg=G " .. mode .. " mode: ", R, V, {
        mode = mode, rows = on_code17(ROWS17, function(l) return "    " .. l end),
        disk = { c1 = "    x = 1  \n    y=2", c2 = "line one  \nline two", c3 = "    z = 3\n    print(z)  " },
      })
    end,
  })
end

local TABS17 = {
  { "code", "if x:\n\ty = 2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "\tout\n" } } },
  { "markdown", "\ttab in markdown\nline two", id = "c2" },
  { "code", "z = 3\n\tprint(z)", id = "c3" },
}
local TABS_ROWS17 = { "if x:", "\ty = 2", OUT_SEP, "  \tout", CELL_SEP, "\ttab in markdown", "line two", CELL_SEP, "z = 3", "\tprint(z)" }
for _, mode in ipairs(MODES17) do
  case("W12 BufWritePre * retab (expandtab) [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode, TABS17, "tabs")
      vim.bo[buf].expandtab = true
      vim.bo[buf].tabstop = 4
      vimhook17("BufWritePre", "retab")
      save17(H, buf)
    end,
    verify = function(R, V)
      local P = "W12 retab " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the notebook opened with the rows the case expects", vim.deep_equal(set.before, TABS_ROWS17), V.dump(set.before))
      local want = { "if x:", "    y = 2", OUT_SEP, "  \tout", CELL_SEP, "\ttab in markdown", "line two", CELL_SEP, "z = 3", "    print(z)" }
      V.chk(P .. "tabs of the code rows became spaces; the tab of the markdown row and of the output row stayed",
            vim.deep_equal(set.after, want), V.dump(set.after))
      V.chk(P .. "no ERROR or WARN, no E-number", #V.level_notes(R, vim.log.levels.WARN) == 0 and not (set.messages or ""):find("E%d+:"),
            V.dump({ R.notes, set.messages }))
      local d = V.disk(set.path)
      V.chk(P .. "the .ipynb holds the code cells with spaces and the markdown cell with its tab",
            d.c1 == "if x:\n    y = 2" and d.c2 == "\ttab in markdown\nline two" and d.c3 == "z = 3\n    print(z)", V.dump(d))
    end,
  })
end

-- ── W13 a hook that removes the trailing blank rows ──
local TAIL17 = {
  { "code", "x = 1\ny=2", id = "c1" },
  { "markdown", "tail\n\n\n", id = "c2" },
}
local TAIL_ROWS17 = { "x = 1", "y=2", CELL_SEP, "tail", "", "" }
for _, w in ipairs({ { "BufWritePost", "edit" }, { "BufWritePost", "command" }, { "BufWritePre", "edit" }, { "BufWritePre", "command" } }) do
  local ev, mode = w[1], w[2]
  case("W13 " .. ev .. " hook removing the trailing blank rows, the last cell is markdown [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode, TAIL17, "tail")
      if ev == "BufWritePost" then
        hook17(buf, ev, function()
          local n = vim.api.nvim_buf_line_count(buf)
          local last = n
          while last > 1 and vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] == "" do last = last - 1 end
          vim.api.nvim_buf_set_lines(buf, last, n, false, {})
        end)
      else
        -- (the usual snippet, in Vimscript)
        vimhook17("BufWritePre", [[silent! %s/\($\n\s*\)\+\%$//e]])
      end
      save17(H, buf)
      H.set("lua_log", (function()
        local f = io.open(require("jupynvim.log").path())
        local t = f and f:read("*a") or ""
        if f then f:close() end
        return t
      end)())
    end,
    verify = function(R, V)
      local P = "W13 " .. ev .. " " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the notebook opened with the rows the case expects", vim.deep_equal(set.before, TAIL_ROWS17), V.dump(set.before))
      V.chk(P .. ":w did not raise and the rows are back", set.ok == true and vim.deep_equal(set.after, TAIL_ROWS17), V.dump({ set.ok, set.err, set.after }))
      V.chk(P .. "no ERROR or WARN, no E-number", #V.level_notes(R, vim.log.levels.WARN) == 0 and not (set.messages or ""):find("E%d+:"),
            V.dump({ R.notes, set.messages }))
      V.chk(P .. "the buffer is saved (the rows are the rows saved)", set.modified == false, tostring(set.modified))
      no_report17(P, R, V)
      V.chk(P .. "the cell mode and 'modifiable' are what they were", set.mode_after == mode and set.modifiable_after == (mode == "edit"),
            V.dump({ set.mode_after, set.modifiable_after }))
      V.chk(P .. "the log says it put back 2 rows outside the code cells (INFO)",
            (set.lua_log or ""):find("savehooks: " .. ev .. " put back 2 rows outside the code cells", 1, true) ~= nil,
            (set.lua_log or ""):sub(-600))
      local d = V.disk(set.path)
      V.chk(P .. "the .ipynb holds the markdown cell with its blank rows", d.c2 ~= nil and d.c2:match("^tail\n\n") ~= nil, V.dump(d))
    end,
  })
end

-- a hook that removes the trailing blank rows of a notebook that ends in an empty code cell (the blank row is a code row: kept)
case("W13 BufWritePre hook removing the trailing blank rows, the last cell is an empty code cell [edit mode]", {
  run = function(H)
    local buf = open17(H, "edit", { { "code", "x = 1", id = "c1" }, { "code", "", id = "c2" } }, "emptylast")
    vimhook17("BufWritePre", [[silent! %s/\($\n\s*\)\+\%$//e]])
    save17(H, buf)
  end,
  verify = function(R, V)
    local set = R.set
    V.chk("W13 empty last code cell: :w did not raise, no ERROR or WARN",
          set.ok == true and #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump({ set.err, R.notes }))
    local d = V.disk(set.path)
    V.chk("W13 empty last code cell: the file keeps both cells", d.c1 == "x = 1" and d.c2 == "", V.dump({ d, set.before, set.after }))
  end,
})

-- a hook that deletes the trailing blank rows with :delete (no silent), on a markdown last cell with four blank
-- rows: the rows it takes away come back and the save gives no "4 fewer lines" (a file of the code view has no
-- blank row to take away)
local TAIL4_17 = { { "code", "x = 1\ny=2", id = "c1" }, { "markdown", "tail\n\n\n\n\n", id = "c2" } }
local TAIL4_ROWS17 = { "x = 1", "y=2", CELL_SEP, "tail", "", "", "", "" }
for _, w in ipairs({ { "BufWritePre", "edit" }, { "BufWritePre", "command" }, { "BufWritePost", "edit" }, { "BufWritePost", "command" } }) do
  local ev, mode = w[1], w[2]
  case("W13 " .. ev .. " hook deleting the trailing blank rows with :delete, the last cell is markdown with four blank rows [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode, TAIL4_17, "tail4")
      hook17(buf, ev, function()
        local last = vim.fn.prevnonblank("$")
        if last < vim.fn.line("$") then vim.cmd((last + 1) .. ",$delete _") end
      end)
      save17(H, buf)
    end,
    verify = function(R, V)
      local P = "W13 " .. ev .. " :delete " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the notebook opened with the rows the case expects", vim.deep_equal(set.before, TAIL4_ROWS17), V.dump(set.before))
      V.chk(P .. ":w did not raise and the rows are back", set.ok == true and vim.deep_equal(set.after, TAIL4_ROWS17),
            V.dump({ set.ok, set.err, set.after }))
      V.chk(P .. "no ERROR or WARN, no E-number", #V.level_notes(R, vim.log.levels.WARN) == 0 and not (set.messages or ""):find("E%d+:"),
            V.dump({ R.notes, set.messages }))
      V.chk(P .. "the buffer is saved and in the cell mode it was in", set.modified == false and set.mode_after == mode,
            V.dump({ set.modified, set.mode_after }))
      no_report17(P, R, V)
    end,
  })
end

-- ── W14 undo after a guarded save: one step ──
for _, mode in ipairs(MODES17) do
  case("W14 one typed u after the save gives the rows as they were before it, <C-r> the saved rows [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode)
      vimhook17("BufWritePre", [[%s/\s\+$//e]])
      save17(H, buf)
      -- (cell command mode types u for the cell operations: the text is undone in cell edit mode)
      if mode == "command" then H.CM.enter_edit(buf) end
      vim.api.nvim_feedkeys("u", "tx", false)
      H.set("after_undo", rows_of(buf))
      vim.api.nvim_feedkeys(vim.keycode("<C-r>"), "tx", false)
      H.set("after_redo", rows_of(buf))
    end,
    verify = function(R, V)
      local P = "W14 " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the save trimmed the code rows", vim.deep_equal(set.after, on_code17(ROWS17, trim17)), V.dump(set.after))
      V.chk(P .. "one u gives the rows as they were before the save (the hook's edit and the put back rows are one step)",
            vim.deep_equal(set.after_undo, ROWS17), V.dump(set.after_undo))
      V.chk(P .. "<C-r> gives the saved rows again", vim.deep_equal(set.after_redo, on_code17(ROWS17, trim17)), V.dump(set.after_redo))
    end,
  })
end

-- a hook that ends its change with a break of the undo sequence (let &undolevels = &undolevels, as a hook that makes
-- its own undo points does): the put back joins the hook's change, so one typed u still gives the rows as they were
case("W14 a hook that ends with a break of the undo sequence: one u still gives the rows as they were before the save [edit mode]", {
  run = function(H)
    local buf = open17(H, "edit")
    hook17(buf, "BufWritePre", function()
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "x = 1" }) -- a code row: kept
      vim.api.nvim_buf_set_lines(buf, 6, 7, false, { "line one" }) -- a markdown row: put back
      vim.cmd("let &undolevels = &undolevels")
    end)
    save17(H, buf)
    vim.api.nvim_feedkeys("u", "tx", false)
    H.set("after_undo", rows_of(buf))
  end,
  verify = function(R, V)
    local P = "W14 undo sequence broken by the hook: "
    local want = on_code17(ROWS17, function(l, i) return i == 1 and "x = 1" or l end)
    V.chk(P .. "the save kept the code row and put the markdown row back", vim.deep_equal(R.set.after, want), V.dump(R.set.after))
    V.chk(P .. "one u gives the rows as they were before the save (the put back is joined with the hook's change)",
          vim.deep_equal(R.set.after_undo, ROWS17), V.dump(R.set.after_undo))
  end,
})

-- ── W14 a hook's work on rows outside the code cells leaves no trace a file of the code view would not show ──
-- The notebooks of these cases. CLEAN17: no code row ends in a space, so the trailing-whitespace hook changes only
-- rows outside the code cells (c1's output: rows ending in spaces and an empty line, c2's hard break). BELOW17: the
-- same with a code row of c3 that ends in spaces, below the rows the hook touches. MDLAST17: a code row of c1 ends
-- in spaces and the last row the hook changes is a markdown row (the last cell); OUTLAST17 the same with an output
-- row last.
local CLEAN17 = {
  { "code", "x = 1\ny=2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "out one  \n\nout three\n" } } },
  { "markdown", "line one  \nline two", id = "c2" },
  { "code", "z = 3\nprint(z)", id = "c3" },
}
local BELOW17 = vim.deepcopy(CLEAN17)
BELOW17[3][2] = "z = 3  \nprint(z)"
local MDLAST17 = {
  { "code", "x = 1  \ny=2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "out one  \n\nout three\n" } } },
  { "markdown", "line one  \nline two  ", id = "c2" },
}
-- OUTLAST17: as MDLAST17, the last row the hook changes an output row (c2 is code with an output)
local OUTLAST17 = {
  { "code", "x = 1  \ny=2", id = "c1" },
  { "markdown", "line one  \nline two", id = "c2" },
  { "code", "z = 3", id = "c3", outputs = { { output_type = "stream", name = "stdout", text = "out one\n\nout three  \n" } } },
}

-- the child: the user's edit, typed: `keys` in cell edit mode with the cursor at `pos`, then the step closed as the
-- next typed key closes it (a typed :w comes after Neovim waited for a key)
local function user_edit17(buf, pos, keys)
  vim.api.nvim_win_set_cursor(0, pos)
  vim.api.nvim_feedkeys(vim.keycode(keys), "tx", false)
  vim.cmd("let &undolevels = &undolevels")
end

-- the child: one typed u, in cell edit mode (cell command mode types u for the cell operations)
local function undo17(H, buf, mode)
  if mode == "command" then H.CM.enter_edit(buf) end
  vim.api.nvim_feedkeys("u", "tx", false)
  H.set("after_undo", rows_of(buf))
  H.set("cur_undo", vim.api.nvim_win_get_cursor(0))
  H.set("modified_undo", vim.bo[buf].modified)
end

-- the hooks of these cases: the Vimscript snippet, and the shape of MiniTrailspace.trim() (the view kept around a
-- keeppatterns %s, in a Lua callback)
local NOTRACE17 = {
  { "%s/\\s\\+$//e", function(ev) vimhook17(ev, [[%s/\s\+$//e]]) end },
  { "a Lua hook keeping the view (MiniTrailspace.trim)", function(ev)
    vim.api.nvim_create_autocmd(ev, {
      group = vim.api.nvim_create_augroup("save_spec_k17_" .. ev, { clear = true }), pattern = "*",
      callback = function()
        local view = vim.fn.winsaveview()
        vim.cmd([[keeppatterns %s/\s\+$//e]])
        vim.fn.winrestview(view)
      end,
    })
  end },
}
local NOTRACE_RUNS17 = {}
for _, ev in ipairs({ "BufWritePre", "BufWritePost" }) do
  for _, mode in ipairs(MODES17) do
    for _, hook in ipairs(NOTRACE17) do NOTRACE_RUNS17[#NOTRACE_RUNS17 + 1] = { ev = ev, mode = mode, hook = hook } end
  end
end
NOTRACE_RUNS17[#NOTRACE_RUNS17 + 1] = { ev = "BufWritePre", mode = "edit", hook = NOTRACE17[1], remote = true }
NOTRACE_RUNS17[#NOTRACE_RUNS17 + 1] = { ev = "BufWritePre", mode = "command", hook = NOTRACE17[1], remote = true }
for _, w in ipairs(NOTRACE_RUNS17) do
  local ev, mode, hook = w.ev, w.mode, w.hook
  do
    case("W14 " .. ev .. " " .. hook[1] .. " that changed only rows outside the code cells" .. (w.remote and ", a notebook on a remote" or "")
         .. ": no undo step, the cursor stays, one u undoes the edit [" .. mode .. " mode]", {
      run = function(H)
        local buf
        if w.remote then
          buf = remote_child(H, "R.ipynb", CLEAN17)
          H.CM.enter_edit(buf)
          H.set("before", rows_of(buf))
        else
          buf = open17(H, "edit", CLEAN17, "clean")
        end
        user_edit17(buf, { 1, 0 }, "A0<Esc>") -- x = 1 -> x = 10
        if mode == "command" then H.CM.enter_command(buf) end
        H.set("edited", rows_of(buf))
        H.set("cur_edit", vim.api.nvim_win_get_cursor(0))
        H.set("seq_edit", vim.fn.changenr())
        H.set("jumps_edit", vim.fn.getjumplist())
        hook[2](ev)
        save17(H, buf)
        H.set("jumps_saved", vim.fn.getjumplist())
        H.set("cur_saved", vim.api.nvim_win_get_cursor(0))
        H.set("seq_saved", vim.fn.changenr())
        H.set("mode_saved", H.CM.mode(buf))
        undo17(H, buf, mode)
      end,
      verify = function(R, V)
        local P = "W14 no trace " .. ev .. " " .. hook[1] .. (w.remote and " remote" or "") .. " " .. mode .. " mode: "
        local set = R.set
        local want = vim.deepcopy(set.before or {})
        want[1] = "x = 10"
        V.chk(P .. "the user's edit is in the rows before the save (x = 10), the hook has rows to trim outside the code cells",
              vim.deep_equal(set.edited, want) and #vim.tbl_filter(function(l) return l:find("%s$") ~= nil end, set.before or {}) >= 2,
              V.dump({ set.before, set.edited }))
        V.chk(P .. ":w did not raise and every row is as the user left it", set.ok == true and vim.deep_equal(set.after, set.edited),
              V.dump({ set.err, set.after }))
        V.chk(P .. "no ERROR or WARN, no E-number", #V.level_notes(R, vim.log.levels.WARN) == 0 and not (set.messages or ""):find("E%d+:"),
              V.dump({ R.notes, set.messages }))
        V.chk(P .. "the buffer is saved and in the cell mode it was in", set.modified == false and set.mode_saved == mode,
              V.dump({ set.modified, set.mode_saved }))
        -- (the hook's command changed only rows the guard put back: a file of the code view has nothing to trim)
        no_report17(P, R, V)
        V.chk(P .. "the cursor is where the user's edit left it", vim.deep_equal(set.cur_saved, set.cur_edit),
              V.dump({ edit = set.cur_edit, saved = set.cur_saved }))
        V.chk(P .. "the undo state is the user's edit (the hook left no step on the way back)", set.seq_saved == set.seq_edit,
              V.dump({ set.seq_edit, set.seq_saved }))
        V.chk(P .. "the jump list is as before the save (<C-o> goes where it went)", vim.deep_equal(set.jumps_saved, set.jumps_edit),
              V.dump({ set.jumps_edit, set.jumps_saved }))
        V.chk(P .. "one typed u undoes the user's edit (x = 1), every other row as it was",
              vim.deep_equal(set.after_undo, set.before), V.dump(set.after_undo))
        V.chk(P .. "after that u the notebook is modified (its rows are not the file's) and the cursor is on the edited row",
              set.modified_undo == true and (set.cur_undo or {})[1] == 1, V.dump({ set.modified_undo, set.cur_undo }))
      end,
    })
  end
end

-- the same hook with the cursor in c3, a short window scrolled down to it: neither the cursor nor the view moves
-- (a notebook has one window: a second one on it is closed, lua/jupynvim/init.lua)
for _, mode in ipairs(MODES17) do
  case("W14 %s/\\s\\+$//e matching only rows outside the code cells: the cursor and the view stay [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, "edit", CLEAN17, "clean2")
      -- (a short window on the notebook, under another buffer's: the view scrolls to follow the cursor)
      local nbwin = vim.api.nvim_get_current_win()
      vim.cmd("aboveleft new")
      vim.cmd("resize 16")
      vim.api.nvim_set_current_win(nbwin)
      local rows = rows_of(buf)
      local z
      for i, l in ipairs(rows) do if l == "z = 3" then z = i end end
      user_edit17(buf, { z, 0 }, "A0<Esc>") -- z = 3 -> z = 30
      if mode == "command" then H.CM.enter_command(buf) end
      H.set("z", z)
      H.set("view_edit", vim.fn.winsaveview())
      vimhook17("BufWritePre", [[%s/\s\+$//e]])
      save17(H, buf)
      H.set("view_saved", vim.fn.winsaveview())
      undo17(H, buf, mode)
    end,
    verify = function(R, V)
      local P = "W14 cursor " .. mode .. " mode: "
      local set = R.set
      local e, s = set.view_edit or {}, set.view_saved or {}
      V.chk(P .. ":w did not raise, no ERROR or WARN, the buffer is saved",
            set.ok == true and #V.level_notes(R, vim.log.levels.WARN) == 0 and set.modified == false, V.dump({ set.err, R.notes, set.modified }))
      V.chk(P .. "the window is scrolled down to the edited row before the save", e.lnum == set.z and (e.topline or 1) > 1, V.dump({ set.z, e }))
      V.chk(P .. "the cursor is on the edited row, at its column, and the window's top row is as before the save",
            s.lnum == e.lnum and s.col == e.col and s.topline == e.topline, V.dump({ e, s }))
      V.chk(P .. "one typed u undoes the user's edit, the cursor on that row",
            (set.after_undo or {})[set.z] == "z = 3" and (set.cur_undo or {})[1] == set.z, V.dump({ set.after_undo, set.cur_undo }))
    end,
  })
end

-- a hook that trims a code row too (a change of the code): it stays one step, the cursor where a file of the code view
-- has it; the rows put back leave nothing in that step
for _, ev in ipairs({ "BufWritePre", "BufWritePost" }) do
  for _, mode in ipairs(MODES17) do
  case("W14 " .. ev .. " %s/\\s\\+$//e trimming a code row below an output it also touches: the cursor on that code row after :w and after u [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode, BELOW17, "below")
      vim.api.nvim_win_set_cursor(0, { 1, 2 })
      vimhook17(ev, [[%s/\s\+$//e]])
      save17(H, buf)
      H.set("cur_saved", vim.api.nvim_win_get_cursor(0))
      undo17(H, buf, mode)
    end,
    verify = function(R, V)
      local P = "W14 code row below " .. ev .. " " .. mode .. " mode: "
      local set = R.set
      local z
      for i, l in ipairs(set.before or {}) do if l == "z = 3  " then z = i end end
      local want = vim.deepcopy(set.before or {})
      if z then want[z] = "z = 3" end
      V.chk(P .. ":w trimmed the code row and nothing else, no ERROR or WARN",
            z ~= nil and set.ok == true and vim.deep_equal(set.after, want) and #V.level_notes(R, vim.log.levels.WARN) == 0,
            V.dump({ set.before, set.after, R.notes }))
      V.chk(P .. "the cursor is on the trimmed code row (the hook's last change), as in a file of the code view",
            (set.cur_saved or {})[1] == z, V.dump({ z, set.cur_saved }))
      V.chk(P .. "one typed u gives the rows before the save", vim.deep_equal(set.after_undo, set.before), V.dump(set.after_undo))
      V.chk(P .. "that u puts the cursor on the code row it changed back, not on a row outside the code cells",
            (set.cur_undo or {})[1] == z, V.dump({ z, set.cur_undo }))
    end,
  })
  end
end

-- the hook's last change is on a markdown row or an output row, which is put back: the cursor stays where the user was
for _, w in ipairs({ { "a markdown row", MDLAST17 }, { "an output row", OUTLAST17 } }) do
  for _, mode in ipairs(MODES17) do
  case("W14 %s/\\s\\+$//e whose last change is " .. w[1] .. ": the cursor stays where the user was [" .. mode .. " mode]", {
    run = function(H)
      local buf = open17(H, mode, w[2], "last")
      vim.api.nvim_win_set_cursor(0, { 2, 1 })
      H.set("cur_before", vim.api.nvim_win_get_cursor(0))
      vimhook17("BufWritePre", [[%s/\s\+$//e]])
      save17(H, buf)
      H.set("cur_saved", vim.api.nvim_win_get_cursor(0))
    end,
    verify = function(R, V)
      local P = "W14 last change " .. w[1] .. " " .. mode .. " mode: "
      local set = R.set
      local want = vim.deepcopy(set.before or {})
      want[1] = "x = 1"
      V.chk(P .. ":w trimmed the code row and nothing else, no ERROR or WARN",
            set.ok == true and (set.before or {})[1] == "x = 1  " and vim.deep_equal(set.after, want) and #V.level_notes(R, vim.log.levels.WARN) == 0,
            V.dump({ set.before, set.after, R.notes }))
      V.chk(P .. "the cursor is where the user was", vim.deep_equal(set.cur_saved, set.cur_before), V.dump({ set.cur_before, set.cur_saved }))
    end,
  })
  end
end

-- ── W14 the hook's line-count report: none on :wall, none when the hook errors, 'report' back on every path ──
-- :wall with two notebooks in two tab pages, an edit typed in each, the hook matching only rows outside their code
-- cells: neither save gives a report ("3 substitutions on 3 lines" counted the rows the guard put back)
for _, mode in ipairs(MODES17) do
  case("W14 :wall, two notebooks in two tab pages, %s/\\s\\+$//e matching only rows outside the code cells: no line-count report [" .. mode .. " mode]", {
    run = function(H)
      local a = open17(H, "edit", CLEAN17, "wallA")
      user_edit17(a, { 1, 0 }, "A0<Esc>")
      if mode == "command" then H.CM.enter_command(a) end
      vim.cmd("tabnew")
      local pb = H.nb(CLEAN17, "wallB")
      local b = H.open(pb)
      H.CM.enter_edit(b)
      local z
      for i, l in ipairs(rows_of(b)) do if l == "z = 3" then z = i end end
      user_edit17(b, { z, 0 }, "A0<Esc>") -- z = 3 -> z = 30
      if mode == "command" then H.CM.enter_command(b) end
      H.set("path_b", pb)
      H.set("edited_a", rows_of(a))
      H.set("edited_b", rows_of(b))
      vimhook17("BufWritePre", [[%s/\s\+$//e]])
      save17(H, b, "wall")
      H.set("after_a", rows_of(a))
      H.set("modified_a", vim.bo[a].modified)
    end,
    verify = function(R, V)
      local P = "W14 :wall " .. mode .. " mode: "
      local set = R.set
      local wa, wb = vim.deepcopy(set.before or {}), vim.deepcopy(set.before or {})
      wa[1] = "x = 10"
      for i, l in ipairs(wb) do if l == "z = 3" then wb[i] = "z = 30" end end
      V.chk(P .. "both notebooks hold the user's edit (and rows outside the code cells the hook matches)",
            vim.deep_equal(set.edited_a, wa) and vim.deep_equal(set.edited_b, wb), V.dump({ set.edited_a, set.edited_b }))
      V.chk(P .. ":wall did not raise and every row of both is as the user left it",
            set.ok == true and vim.deep_equal(set.after_a, wa) and vim.deep_equal(set.after, wb), V.dump({ set.err, set.after_a, set.after }))
      V.chk(P .. "both are saved, no ERROR or WARN, no E-number",
            set.modified == false and set.modified_a == false and #V.level_notes(R, vim.log.levels.WARN) == 0
              and not (set.messages or ""):find("E%d+:"), V.dump({ set.modified, set.modified_a, R.notes, set.messages }))
      local da, db = V.disk(set.path), V.disk(set.path_b)
      V.chk(P .. "the files hold the edits and c2's hard break", da.c1 == "x = 10\ny=2" and db.c3 == "z = 30\nprint(z)"
              and da.c2 == "line one  \nline two" and db.c2 == "line one  \nline two", V.dump({ da, db }))
      no_report17(P, R, V)
    end,
  })
end

-- a hook that trims and then raises: the rows are put back, the error is said once, there is no report and 'report'
-- is back; a hook that sets 'report' keeps the value it set, as with a file
case("W14 a hook that trims, then raises: no line-count report, 'report' back, the error said once [edit mode]", {
  run = function(H)
    local buf = open17(H, "edit", CLEAN17, "boom")
    hook17(buf, "BufWritePre", function()
      vim.cmd([[%s/\s\+$//e]])
      error("hook went wrong")
    end)
    save17(H, buf)
  end,
  verify = function(R, V)
    local P = "W14 report, a hook that raises: "
    local set = R.set
    local errors = V.level_notes(R, vim.log.levels.ERROR)
    V.chk(P .. ":w did not raise, the rows are as before, the buffer is saved",
          set.ok == true and vim.deep_equal(set.after, set.before) and set.modified == false, V.dump({ set.err, set.after, set.modified }))
    V.chk(P .. "exactly one ERROR is said, naming the error", #errors == 1 and errors[1][1]:find("hook went wrong", 1, true) ~= nil,
          V.dump(R.notes))
    no_report17(P, R, V)
  end,
})
case("W14 a hook that sets 'report' keeps the value it set [command mode]", {
  run = function(H)
    local buf = open17(H, "command", CLEAN17, "setreport")
    hook17(buf, "BufWritePre", function()
      vim.cmd([[%s/\s\+$//e]])
      vim.go.report = 0
    end)
    save17(H, buf)
  end,
  verify = function(R, V)
    local P = "W14 report, a hook that sets it: "
    local set = R.set
    V.chk(P .. ":w did not raise, the rows are as before, the buffer is saved",
          set.ok == true and vim.deep_equal(set.after, set.before) and set.modified == false, V.dump({ set.err, set.after, set.modified }))
    V.chk(P .. "the save gives no line-count report", #reports17(set) == 0, V.dump(save_messages17(set)))
    V.chk(P .. "'report' is what the hook set (0)", set.report_before == 2 and set.report_after == 0, V.dump({ set.report_before, set.report_after }))
  end,
})
-- the guard's own paths (lsp/savehooks.lua, M.fire, called as M._bufwrite calls it): a run of the hooks that raises
-- gets 'report' back and is an error of the event; with no snapshot (the rows could not be read) the guard is off
-- and the hooks run with the user's 'report' (their report counts rows that stay as they changed them)
case("W14 'report' on the guard's own paths: a run that raises, no snapshot [edit mode]", {
  run = function(H)
    local buf = open17(H, "edit", CLEAN17, "paths")
    vimhook17("BufWritePre", [[%s/\s\+$//e]]) -- (a hook not the plugin's own: the guard is on)
    local HK = require("jupynvim.lsp.savehooks")
    local during = {}
    local ok, err = HK.fire(buf, "BufWritePre", function()
      during.raise = vim.go.report
      error("run went wrong")
    end)
    H.set("raise", { ok = ok, err = tostring(err), during = during.raise, after = vim.go.report })
    local snapshot = HK.snapshot
    HK.snapshot = function() error("no rows") end
    ok, err = HK.fire(buf, "BufWritePre", function()
      during.nosnap = vim.go.report
      return true
    end)
    HK.snapshot = snapshot
    H.set("nosnap", { ok = ok, during = during.nosnap, after = vim.go.report })
  end,
  verify = function(R, V)
    local P = "W14 report, the guard's paths: "
    local r, n = R.set.raise or {}, R.set.nosnap or {}
    V.chk(P .. "a run that raises: 'report' is raised while it runs, back to 2 after, and the run's error is the event's",
          r.during == 2147483647 and r.after == 2 and r.ok == false and (r.err or ""):find("run went wrong", 1, true) ~= nil, V.dump(r))
    V.chk(P .. "no snapshot: the hooks run with the user's 'report', which stays", n.ok == true and n.during == 2 and n.after == 2,
          V.dump(n))
  end,
})

-- ── W15 a notebook on a remote, and a plain file of a remote ──
for _, mode in ipairs(MODES17) do
  case("W15 a notebook on a remote, BufWritePre * %s/\\s\\+$//e [" .. mode .. " mode]", {
    run = function(H)
      local buf, rhome = remote_child(H, "R.ipynb", SRC17)
      if mode == "edit" then H.CM.enter_edit(buf) end
      local path = rhome .. "/R.ipynb"
      H.set("path", path)
      H.set("buf", buf)
      H.set("mode_before", H.CM.mode(buf))
      H.set("before", rows_of(buf))
      vimhook17("BufWritePre", [[%s/\s\+$//e]])
      save17(H, buf)
    end,
    verify = function(R, V)
      check17("W15 remote notebook " .. mode .. " mode: ", R, V, {
        mode = mode, rows = on_code17(ROWS17, trim17),
        disk = { c1 = "x = 1\ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" },
      })
    end,
  })
end

case("W15 a jupynvim:// plain file: the hook trims every row and they stay trimmed", {
  run = function(H)
    local buf, rhome = remote_child(H, "x.txt", nil, "one  \ntwo\t \n  \nfour\n")
    H.set("rhome", rhome)
    H.set("before", rows_of(buf))
    vimhook17("BufWritePre", [[%s/\s\+$//e]])
    save17(H, buf)
  end,
  verify = function(R, V)
    local set = R.set
    V.chk("W15 plain file: the file opened with its rows", vim.deep_equal(set.before, { "one  ", "two\t ", "  ", "four" }), V.dump(set.before))
    V.chk("W15 plain file: every row is trimmed in the buffer (no guard: its rows are the file)",
          set.ok == true and vim.deep_equal(set.after, { "one", "two", "", "four" }), V.dump({ set.ok, set.err, set.after }))
    V.chk("W15 plain file: the file on the remote holds the trimmed rows", V.read(set.rhome .. "/x.txt") == "one\ntwo\n\nfour\n",
          V.dump(V.read(set.rhome .. "/x.txt")))
    V.chk("W15 plain file: no ERROR or WARN", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
    -- (a file: the hook's report is Neovim's, as for any file: three rows trimmed)
    V.chk("W15 plain file: the save gives the hook's line-count report, as for any file", #reports17(set) == 1,
          V.dump(save_messages17(set)))
    V.chk("W15 plain file: 'report' is its value after the save", set.report_before == 2 and set.report_after == 2,
          V.dump({ set.report_before, set.report_after }))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- W16 to W20: nothing but the save's own work writes a notebook while its save events run
-- ═══════════════════════════════════════════════════════════════════════════
-- A hook that waits on the event loop (vim.wait, a synchronous vim.lsp.buf.format or conform.format,
-- request_sync) gives every kernel event, timer and reply a turn. The frame clock of the notebook
-- (notebook/frame.lua) is held from the start of each save event until its work has ended, and a cell action in
-- flight lands before the first event (init.lua, M._settle), so the rows, 'modifiable' and 'modified' are the
-- save's own to change. The notebook: c1 code (`x = 1`, `y = 2`) with the output `one`, c2 markdown (`notes  `, a
-- hard break, and `end`), c3 code (`z = 3`). tests/lib/lsp/outputs.lua (O) makes outputs arrive as a kernel's
-- events do.
local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
local SRC19 = {
  { "code", "x = 1\ny = 2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
  { "markdown", "notes  \nend", id = "c2" },
  { "code", "z = 3", id = "c3" },
}
-- the same, unformatted (W17)
local SRC19F = {
  { "code", "x=1\ny=2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
  { "markdown", "notes  \nend", id = "c2" },
  { "code", "z=3", id = "c3" },
}
local FMT19 = "y = 2  # formatted"
local ONE19 = { "  one" }

-- the rows of SRC19's notebook: c1's `y = 2` row as `o.hook` has it, c1's output rows `o.out` (none: no region),
-- c3's row `o.z`
local function rows19(o)
  local rows = { o.x or "x = 1", o.hook or "y = 2" }
  if o.out and #o.out > 0 then
    rows[#rows + 1] = OUT_SEP
    vim.list_extend(rows, o.out)
  end
  vim.list_extend(rows, { CELL_SEP, "notes  ", "end", CELL_SEP, o.z or "z = 3" })
  return rows
end

-- the child: the frame clock of `buf`
local function frames19(buf)
  local st = require("jupynvim.notebook.frame")._stats[buf]
  return st and st.frames or 0
end
local function held19(buf)
  local F = require("jupynvim.notebook.frame")
  return F.held ~= nil and F.held(buf) == true
end

-- the child: the notebook `cells` open in cell mode `mode`, local or on the remote; what a case checks first is set
local function open19(H, mode, o)
  o = o or {}
  local buf, path
  if o.remote then
    local rhome
    buf, rhome = remote_child(H, "R.ipynb", o.cells or SRC19)
    path = rhome .. "/R.ipynb"
  else
    path = H.nb(o.cells or SRC19, o.name)
    buf = H.open(path)
  end
  if mode == "edit" then H.CM.enter_edit(buf) end
  H.set("path", path)
  H.set("buf", buf)
  H.set("mode_before", H.CM.mode(buf))
  H.set("before", rows_of(buf))
  return buf, path
end

-- the child: what a save left, right after it and once the buffer's frame clock has run
local function after19(H, buf)
  local nb = H.NB.get(buf)
  H.set("rows_now", rows_of(buf))
  H.set("modified_now", vim.bo[buf].modified)
  H.set("held_now", held19(buf))
  H.set("mode_now", H.CM.mode(buf))
  H.set("modifiable_now", vim.bo[buf].modifiable)
  H.set("settled", O.settled(buf, 5000))
  H.wait(function() return false end, 150)
  H.set("rows_settled", rows_of(buf))
  H.set("modified_settled", vim.bo[buf].modified)
  H.set("mode_settled", H.CM.mode(buf))
  H.set("modifiable_settled", vim.bo[buf].modifiable)
  H.set("out_lines", nb and nb.cells[1] and H.NB.output_lines(nb.cells[1]) or {})
  H.set("frames", frames19(buf))
  H.set("messages", vim.fn.execute("messages"))
  H.set("lua_log", (function()
    local f = io.open(require("jupynvim.log").path())
    local t = f and f:read("*a") or ""
    if f then f:close() end
    return t
  end)())
end

-- the child: a real command, with the messages it adds read as the save does
local function save19(H, buf, cmd)
  H.set("messages_pre", vim.fn.execute("messages"))
  local ok, err = pcall(vim.cmd, cmd or "write")
  H.set("ok", ok)
  H.set("err", (not ok) and tostring(err) or nil)
  after19(H, buf)
end

-- the parent: nothing is said, no row of an output was refused, nothing of the guard failed
local function clean19(P, R, V)
  local set = R.set
  V.chk(P .. "no ERROR or WARN is said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
  local text = set.messages or ""
  V.chk(P .. "no `outputs are read-only` and no E-number in :messages",
        not text:find("outputs are read-only", 1, true) and not text:find("E%d+:"), V.dump(text))
  local said = {}
  for line in (set.lua_log or ""):gmatch("[^\n]*savehooks:[^\n]*") do said[#said + 1] = line:sub(1, 300) end
  V.chk(P .. "the log holds no `savehooks:` line", #said == 0, V.dump(said))
end

-- the parent: the clock was held while the hook waited (no frame ran in the event), and was given back
local function held_in_hook19(P, R, V)
  local set = R.set
  V.chk(P .. "the frame clock was held while the hook waited: no frame ran in the event",
        set.frames_a ~= nil and set.frames_a == set.frames_b and set.held_in_hook == true, V.dump({ set.frames_a, set.frames_b, set.held_in_hook }))
  V.chk(P .. "the hold is given back when the save is over and the clock has run once",
        set.held_now == false and set.settled == true and (set.frames or 0) > (set.frames_b or 0), V.dump({ set.held_now, set.settled, set.frames, set.frames_b }))
end

-- the parent: the cell mode and 'modifiable' are what they were
local function mode19(P, R, V, mode)
  local set = R.set
  V.chk(P .. "the cell mode and the buffer's 'modifiable' are what they were",
        set.mode_now == mode and set.modifiable_now == (mode == "edit") and set.mode_settled == mode
        and set.modifiable_settled == (mode == "edit"), V.dump({ set.mode_now, set.modifiable_now, set.mode_settled, set.modifiable_settled }))
end

-- ── W16 outputs arrive while a hook waits, BufWritePre and BufWritePost, both modes, local and on a remote ──
local function w16(event, mode, remote)
  local P = ("W16 %s hook, outputs arrive while it waits, %s mode%s: "):format(event, mode, remote and ", a notebook on a remote" or "")
  case((P:gsub(": $", "")), {
    run = function(H)
      local buf, path = open19(H, mode, { remote = remote })
      local fired = 0
      hook17(buf, event, function()
        fired = fired + 1
        if fired > 1 then return end
        H.set("frames_a", frames19(buf))
        O.arrive(buf, 1, "one\ntwo\nthree\n")
        vim.wait(300)
        H.set("frames_b", frames19(buf))
        H.set("held_in_hook", held19(buf))
        vim.api.nvim_buf_set_lines(buf, 1, 2, false, { FMT19 })
      end)
      save19(H, buf)
      if event == "BufWritePost" then
        -- a file with the same hook: Neovim leaves 'modified' off after the BufWritePost autocmds of a write (the
        -- hook's row is in the buffer and the next write has it), and so does a notebook's save
        local f = H.dir .. "/plain.txt"
        vim.fn.writefile({ "a" }, f)
        vim.cmd("tabnew " .. vim.fn.fnameescape(f))
        local pbuf = vim.api.nvim_get_current_buf()
        vim.api.nvim_create_autocmd("BufWritePost", { buffer = pbuf, callback = function()
          vim.api.nvim_buf_set_lines(pbuf, 0, 1, false, { "b" })
        end })
        vim.cmd("write")
        H.set("plain_modified", vim.bo[pbuf].modified)
        H.set("plain_rows", rows_of(pbuf))
        vim.cmd("tabclose")
        vim.api.nvim_set_current_buf(buf)
        local ok2 = pcall(vim.cmd, "write")
        H.wait(function() return false end, 200)
        H.set("second_ok", ok2)
        H.set("disk_second", H.disk(path))
      end
      H.set("disk", H.disk(path))
    end,
    verify = function(R, V)
      local set = R.set
      V.chk(P .. "the notebook opened with its rows, in the cell mode the case names",
            vim.deep_equal(set.before, rows19({ out = ONE19 })) and set.mode_before == mode, V.dump({ set.mode_before, set.before }))
      V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
      held_in_hook19(P, R, V)
      clean19(P, R, V)
      V.chk(P .. "right after the save the rows are the rows before with only the hook's row changed (the output still `one`)",
            vim.deep_equal(set.rows_now, rows19({ hook = FMT19, out = ONE19 })), V.dump(set.rows_now))
      V.chk(P .. "once the frame clock has run the output rows are `one`, `two`, `three` and the hook's row is kept",
            vim.deep_equal(set.rows_settled, rows19({ hook = FMT19, out = { "  one", "  two", "  three" } })), V.dump(set.rows_settled))
      mode19(P, R, V, mode)
      local d = set.disk or {}
      if event == "BufWritePre" then
        V.chk(P .. "the .ipynb read back has the hook's row in c1 and c2's hard break",
              d.c1 == "x = 1\n" .. FMT19 and d.c2 == "notes  \nend" and d.c3 == "z = 3", V.dump(d))
      else
        V.chk(P .. "the first write was made before the hook's row (c2's hard break is there), 'modified' is what a file's save leaves after the same hook, and a second :w writes the row",
              set.plain_modified ~= nil and set.modified_now == set.plain_modified and vim.deep_equal(set.plain_rows, { "b" }) and set.second_ok == true
              and (set.disk_second or {}).c1 == "x = 1\n" .. FMT19 and (set.disk_second or {}).c2 == "notes  \nend",
              V.dump({ set.modified_now, set.plain_modified, set.second_ok, set.disk_second }))
      end
    end,
  })
end
for _, mode in ipairs(MODES17) do
  w16("BufWritePre", mode, false)
  w16("BufWritePost", mode, false)
  w16("BufWritePre", mode, true)
end

-- ── W16 every writer of a notebook's rows, one by one: it asks, the hook waits, nothing is drawn until it is over ──
-- (the frame clock's stages and the kernel's events: each is asked for as the plugin asks for it)
local function cell_event19(ev)
  return function(H, buf, nb)
    H.J._handle_cell_event({ session_id = nb.session_id, cell_id = "c1", event = ev }, nil)
  end
end
local function model19(text)
  return function(nb) nb.cells[1].outputs = { { output_type = "stream", name = "stdout", text = text } } end
end
local WRITERS19 = {
  { "stream", fire = cell_event19({ kind = "stream", name = "stdout", text = "two\nthree\n" }) },
  { "execute_input", fire = function(H, buf, nb)
      cell_event19({ kind = "execute_input", execution_count = 7 })(H, buf, nb)
      cell_event19({ kind = "status", state = "idle" })(H, buf, nb)
    end },
  { "execute_result", fire = cell_event19({ kind = "execute_result", execution_count = 2, data = { ["text/plain"] = "42" } }) },
  { "display_data", fire = cell_event19({ kind = "display_data", data = { ["text/plain"] = "shown" } }) },
  { "error", fire = cell_event19({ kind = "error", ename = "ValueError", evalue = "bad", traceback = { "Traceback", "ValueError: bad" } }) },
  { "clear_output", fire = cell_event19({ kind = "clear_output" }) },
  { "update_display_data",
    pre = cell_event19({ kind = "display_data", data = { ["text/plain"] = "first" }, transient = { display_id = "d1" } }),
    fire = cell_event19({ kind = "update_display_data", display_id = "d1", data = { ["text/plain"] = "second" } }) },
  { "widget keep-clean sync", fire = function(H, buf, nb)
      model19("one\nwidget\n")(nb)
      H.J._queue_output_sync(buf, nb, "c1", { keep_clean = true })
    end },
  { "modified flag", event = "BufWritePost", no_edit = true, fire = function(H, buf, nb)
      require("jupynvim.notebook.frame").request(nb, { modified = true })
    end },
  { "prefetch", fire = function(H, buf, nb) require("jupynvim.notebook.frame").request(nb, { prefetch = "c1" }) end },
  { "render", fire = function(H, buf, nb) require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(buf)) end },
  { "busy ticker", fire = function(H, buf, nb)
      require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(buf), { exec_tick = true })
    end },
  { "repaint", fire = function(H, buf, nb)
      require("jupynvim.notebook.frame").request(nb, { repaint = { redraw = true, statuscolumn = true } })
    end },
}
for _, w in ipairs(WRITERS19) do
  for _, mode in ipairs(MODES17) do
    local P = ("W16 writer `%s` asked while the hook waits, %s mode: "):format(w[1], mode)
    local event = w.event or "BufWritePre"
    case((P:gsub(": $", "")), {
      run = function(H)
        local buf = open19(H, mode)
        local nb = H.NB.get(buf)
        if w.pre then
          w.pre(H, buf, nb)
          O.settled(buf, 3000)
          H.wait(function() return false end, 100)
          H.set("before", rows_of(buf))
        end
        local fired = 0
        hook17(buf, event, function()
          fired = fired + 1
          if fired > 1 then return end
          H.set("frames_a", frames19(buf))
          H.set("modified_a", vim.bo[buf].modified)
          w.fire(H, buf, nb)
          vim.wait(300)
          H.set("frames_b", frames19(buf))
          H.set("held_in_hook", held19(buf))
          H.set("modified_b", vim.bo[buf].modified)
          if not w.no_edit then vim.api.nvim_buf_set_lines(buf, 1, 2, false, { FMT19 }) end
        end)
        save19(H, buf)
      end,
      verify = function(R, V)
        local set = R.set
        V.chk(P .. "the case ran", set.ok == true, tostring(set.err))
        held_in_hook19(P, R, V)
        clean19(P, R, V)
        local want_now = vim.deepcopy(set.before or {})
        if not w.no_edit and want_now[2] then want_now[2] = FMT19 end
        V.chk(P .. "right after the save the rows are the rows before with only the hook's row changed",
              vim.deep_equal(set.rows_now, want_now), V.dump({ set.before, set.rows_now }))
        V.chk(P .. "once the clock has run the output rows are the model's and the hook's row is kept",
              vim.deep_equal(set.rows_settled, rows19({ hook = (not w.no_edit) and FMT19 or nil, out = set.out_lines })),
              V.dump({ set.out_lines, set.rows_settled }))
        mode19(P, R, V, mode)
        if w[1] == "modified flag" then
          V.chk(P .. "the flag stayed off in the event (the save had cleared it) and is on once the clock has run",
                set.modified_b == false and set.modified_now == false and set.modified_settled == true,
                V.dump({ set.modified_b, set.modified_now, set.modified_settled }))
        end
      end,
    })
  end
end

-- ── W16 a hook that waits while outputs arrive and then raises: the hold is given back on every path ──
for _, event in ipairs({ "BufWritePre", "BufWritePost" }) do
  for _, mode in ipairs(MODES17) do
    local P = ("W16 a %s hook that waits and then raises, %s mode: "):format(event, mode)
    case((P:gsub(": $", "")), {
      run = function(H)
        local buf, path = open19(H, mode)
        local fired = 0
        hook17(buf, event, function()
          fired = fired + 1
          if fired > 1 then return end
          H.set("frames_a", frames19(buf))
          O.arrive(buf, 1, "one\ntwo\nthree\n")
          vim.wait(200)
          H.set("frames_b", frames19(buf))
          H.set("held_in_hook", held19(buf))
          error("boom from the hook")
        end)
        save19(H, buf)
        H.set("disk", H.disk(path))
      end,
      verify = function(R, V)
        local set = R.set
        V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
        held_in_hook19(P, R, V)
        local said = V.level_notes(R, vim.log.levels.WARN)
        V.chk(P .. "the hook's error is said once at ERROR and nothing else is",
              #said == 1 and said[1][2] == vim.log.levels.ERROR and said[1][1]:find("boom from the hook", 1, true) ~= nil, V.dump(R.notes))
        V.chk(P .. "the save was made (the file holds the code and c2's hard break) and the outputs are drawn once the clock has run",
              (set.disk or {}).c1 == "x = 1\ny = 2" and (set.disk or {}).c2 == "notes  \nend"
              and vim.deep_equal(set.rows_settled, rows19({ out = { "  one", "  two", "  three" } })), V.dump({ set.disk, set.rows_settled }))
        mode19(P, R, V, mode)
      end,
    })
  end
end

-- ── W17 conform's format_on_save with a formatter that waits (a member run: the hold is what p2 showed missing) ──
for _, mode in ipairs(MODES17) do
  case("W17 conform format_on_save, a formatter that waits while outputs arrive [" .. mode .. " mode]", {
    run = function(H)
      local buf_of
      H.conform({
        formatters_by_ft = { python = { "waitfmt" } },
        format_on_save = { timeout_ms = 3000 },
        formatters = {
          waitfmt = {
            format = function(_, _, lines, callback)
              H.set("frames_a", frames19(buf_of))
              O.arrive(buf_of, 1, "one\ntwo\nthree\n")
              vim.wait(300)
              H.set("frames_b", frames19(buf_of))
              H.set("held_in_hook", held19(buf_of))
              local out = {}
              for i, line in ipairs(lines) do
                local name, value = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
                out[i] = name and (name .. " = " .. value) or line
              end
              callback(nil, out)
            end,
          },
        },
      })
      local path = H.nb(SRC19F)
      local buf = H.open(path)
      buf_of = buf
      if mode == "edit" then H.CM.enter_edit(buf) end
      H.set("path", path)
      H.set("mode_before", H.CM.mode(buf))
      H.set("before", rows_of(buf))
      save19(H, buf)
      H.set("disk", H.disk(path))
    end,
    verify = function(R, V)
      local P = "W17 " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the notebook opened with its rows", vim.deep_equal(set.before, rows19({ x = "x=1", hook = "y=2", out = ONE19, z = "z=3" })) and set.mode_before == mode,
            V.dump({ set.mode_before, set.before }))
      V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
      held_in_hook19(P, R, V)
      clean19(P, R, V)
      V.chk(P .. "the code is formatted and the rows outside the code cells are as they were right after the save",
            vim.deep_equal(set.rows_now, rows19({ hook = "y = 2", out = ONE19 })), V.dump(set.rows_now))
      V.chk(P .. "the outputs are drawn once the clock has run",
            vim.deep_equal(set.rows_settled, rows19({ hook = "y = 2", out = { "  one", "  two", "  three" } })), V.dump(set.rows_settled))
      mode19(P, R, V, mode)
      local d = set.disk or {}
      V.chk(P .. "the .ipynb holds the formatted code and c2's hard break", d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3" and d.c2 == "notes  \nend", V.dump(d))
    end,
  })
end

-- ── W17 the same through a hook that calls conform.format by itself (LazyVim's autoformat), and a hook that waits on a
-- language server: vim.lsp.buf.format synchronously and request_sync (members run) ──
for _, mode in ipairs(MODES17) do
  case("W17 a BufWritePre hook calling conform.format, a formatter that waits while outputs arrive [" .. mode .. " mode]", {
    run = function(H)
      local buf_of
      local conform = H.conform({
        formatters_by_ft = { python = { "waitfmt" } },
        formatters = {
          waitfmt = {
            format = function(_, _, lines, callback)
              H.set("frames_a", frames19(buf_of))
              O.arrive(buf_of, 1, "one\ntwo\nthree\n")
              vim.wait(300)
              H.set("frames_b", frames19(buf_of))
              H.set("held_in_hook", held19(buf_of))
              local out = {}
              for i, line in ipairs(lines) do
                local name, value = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
                out[i] = name and (name .. " = " .. value) or line
              end
              callback(nil, out)
            end,
          },
        },
      })
      local path = H.nb(SRC19F)
      local buf = H.open(path)
      buf_of = buf
      if mode == "edit" then H.CM.enter_edit(buf) end
      H.set("path", path)
      H.set("mode_before", H.CM.mode(buf))
      H.set("before", rows_of(buf))
      hook17(buf, "BufWritePre", function() conform.format({ bufnr = buf, timeout_ms = 3000 }) end)
      save19(H, buf)
      H.set("disk", H.disk(path))
    end,
    verify = function(R, V)
      local P = "W17 conform.format in a hook " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
      held_in_hook19(P, R, V)
      clean19(P, R, V)
      V.chk(P .. "the code is formatted and the rows outside the code cells are as they were right after the save",
            vim.deep_equal(set.rows_now, rows19({ hook = "y = 2", out = ONE19 })), V.dump(set.rows_now))
      V.chk(P .. "the outputs are drawn once the clock has run",
            vim.deep_equal(set.rows_settled, rows19({ hook = "y = 2", out = { "  one", "  two", "  three" } })), V.dump(set.rows_settled))
      mode19(P, R, V, mode)
      local d = set.disk or {}
      V.chk(P .. "the .ipynb holds the formatted code and c2's hard break", d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3" and d.c2 == "notes  \nend", V.dump(d))
    end,
  })
end

for _, srv in ipairs({ "text", "notebook" }) do
  for _, mode in ipairs(MODES17) do
    case(("W17 a BufWritePre hook calling vim.lsp.buf.format() and request_sync while outputs arrive [%s server, %s mode]"):format(srv, mode), {
      run = function(H)
        local name = H.fake(srv)
        local path = H.nb(SRC19)
        local buf = H.open(path)
        H.set("path", path)
        H.client(buf, name)
        if mode == "edit" then H.CM.enter_edit(buf) end
        H.set("mode_before", H.CM.mode(buf))
        H.set("before", rows_of(buf))
        local fired = 0
        hook17(buf, "BufWritePre", function()
          fired = fired + 1
          if fired > 1 then return end
          H.set("frames_a", frames19(buf))
          O.arrive(buf, 1, "one\ntwo\nthree\n")
          local c = vim.lsp.get_clients({ bufnr = buf, name = name })[1]
          local res = c:request_sync("fake/state", {}, 4000, buf)
          H.set("state_ok", res ~= nil and res.err == nil)
          vim.lsp.buf.format({ bufnr = buf, timeout_ms = 4000 })
          H.set("frames_b", frames19(buf))
          H.set("held_in_hook", held19(buf))
        end)
        save19(H, buf)
        H.set("disk", H.disk(path))
      end,
      verify = function(R, V)
        local P = ("W17 buf.format() and request_sync [%s server, %s mode]: "):format(srv, mode)
        local set = R.set
        V.chk(P .. ":w did not raise and request_sync answered", set.ok == true and set.state_ok == true, tostring(set.err))
        held_in_hook19(P, R, V)
        clean19(P, R, V)
        local want = srv == "text" and { "# formatted", "x = 1", "y = 2", OUT_SEP, "  one", CELL_SEP, "notes  ", "end", CELL_SEP, "z = 3" }
          or { "# formatted", "x = 1", "y = 2", OUT_SEP, "  one", CELL_SEP, "notes  ", "end", CELL_SEP, "# formatted", "z = 3" }
        V.chk(P .. "right after the save the rows are the rows before with the server's edits only (the output still `one`)",
              vim.deep_equal(set.rows_now, want), V.dump(set.rows_now))
        local want2 = vim.deepcopy(want)
        table.insert(want2, 6, "  two")
        table.insert(want2, 7, "  three")
        V.chk(P .. "the outputs are drawn once the clock has run", vim.deep_equal(set.rows_settled, want2), V.dump(set.rows_settled))
        mode19(P, R, V, mode)
        local d = set.disk or {}
        V.chk(P .. "the .ipynb holds the server's edits and c2's hard break",
              d.c1 == "# formatted\nx = 1\ny = 2" and d.c2 == "notes  \nend"
              and d.c3 == (srv == "text" and "z = 3" or "# formatted\nz = 3"), V.dump(d))
      end,
    })
  end
end

-- a language server's workspace/applyEdit while the hook waits (through the plugin's edit path: code rows only, kept)
for _, mode in ipairs(MODES17) do
  case("W17 a BufWritePre hook while the server sends workspace/applyEdit and outputs arrive [text server, " .. mode .. " mode]", {
    run = function(H)
      local name = H.fake("text")
      local path = H.nb(SRC19)
      local buf = H.open(path)
      H.set("path", path)
      H.client(buf, name)
      if mode == "edit" then H.CM.enter_edit(buf) end
      H.set("mode_before", H.CM.mode(buf))
      H.set("before", rows_of(buf))
      local fired = 0
      hook17(buf, "BufWritePre", function()
        fired = fired + 1
        if fired > 1 then return end
        H.set("frames_a", frames19(buf))
        O.arrive(buf, 1, "one\ntwo\nthree\n")
        local c = vim.lsp.get_clients({ bufnr = buf, name = name })[1]
        c:request_sync("fake/applyedit", { uri = vim.uri_from_bufnr(buf), text = "# applied\n" }, 4000, buf)
        vim.wait(300)
        H.set("frames_b", frames19(buf))
        H.set("held_in_hook", held19(buf))
      end)
      save19(H, buf)
      H.set("disk", H.disk(path))
    end,
    verify = function(R, V)
      local P = "W17 workspace/applyEdit in a hook " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
      held_in_hook19(P, R, V)
      clean19(P, R, V)
      V.chk(P .. "right after the save the rows are the rows before with the server's row on c1 only (the output still `one`)",
            vim.deep_equal(set.rows_now, { "# applied", "x = 1", "y = 2", OUT_SEP, "  one", CELL_SEP, "notes  ", "end", CELL_SEP, "z = 3" }), V.dump(set.rows_now))
      V.chk(P .. "the outputs are drawn once the clock has run",
            vim.deep_equal(set.rows_settled, { "# applied", "x = 1", "y = 2", OUT_SEP, "  one", "  two", "  three", CELL_SEP, "notes  ", "end", CELL_SEP, "z = 3" }),
            V.dump(set.rows_settled))
      mode19(P, R, V, mode)
      local d = set.disk or {}
      V.chk(P .. "the .ipynb holds the server's row and c2's hard break", d.c1 == "# applied\nx = 1\ny = 2" and d.c2 == "notes  \nend" and d.c3 == "z = 3", V.dump(d))
    end,
  })
end

-- ── W18 a cell action in flight lands before the first event ──
-- the reply of the notebook's backend call `method` is held back `ms` ms
local function slow_reply19(H, buf, method, ms)
  local cl = H.J._nb_client(H.NB.get(buf))
  local call = cl.call
  cl.call = function(self, m, params, cb, ...)
    if m == method and cb then
      local inner = cb
      cb = function(err, res) vim.defer_fn(function() inner(err, res) end, ms) end
    end
    return call(self, m, params, cb, ...)
  end
end
-- the ids of the .ipynb's cells in order, and their sources
local function disk_cells19(V, path)
  local j = disk_json(V, path)
  local ids, src = {}, {}
  for _, c in ipairs(j and j.cells or {}) do
    ids[#ids + 1] = c.id
    src[c.id] = type(c.source) == "table" and table.concat(c.source) or c.source
  end
  return ids, src
end
local function count19(rows, what)
  local n = 0
  for _, r in ipairs(rows or {}) do
    if r == what then n = n + 1 end
  end
  return n
end
-- Each action as a user runs it: the keys of cell command mode (they wait for the reply of their own action, so
-- the `:w` that follows meets no action in flight: a control) and the call of the API (a line, a mapping or a macro
-- of the user's own, which waits for nothing, with the `:w` fed right behind it).
local ACTIONS19 = {
  { "delete the cell", method = "delete_cell", keys = "dd:w<CR>", lua = "delete_cell(%d)",
    check = function(ids, src, rows)
      return vim.deep_equal(ids, { "c1", "c2" }) and count19(rows, CELL_SEP) == 1 and count19(rows, "z = 3") == 0,
             "no c3 in the rows and the file"
    end },
  { "add a cell above", method = "insert_cell", keys = "a:w<CR>", lua = "add_cell(%d, 'above')",
    check = function(ids, src, rows)
      return #ids == 4 and ids[1] == "c1" and ids[2] == "c2" and ids[4] == "c3" and count19(rows, CELL_SEP) == 3,
             "four cells, the new one above c3"
    end },
  { "add a cell below", method = "insert_cell", keys = "b:w<CR>", lua = "add_cell(%d, 'below')",
    check = function(ids, src, rows)
      return #ids == 4 and ids[3] == "c3" and count19(rows, CELL_SEP) == 3, "four cells, the new one below c3"
    end },
  { "paste a cell", method = "insert_cell", keys = "yyp:w<CR>",
    check = function(ids, src, rows)
      return #ids == 4 and ids[3] == "c3" and src[ids[4]] == "z = 3" and count19(rows, "z = 3") == 2 and count19(rows, CELL_SEP) == 3,
             "four cells, c3 pasted below itself"
    end },
  { "move the cell up", method = "move_cell", lua = "move_cell(%d, -1)",
    check = function(ids, src, rows)
      return vim.deep_equal(ids, { "c1", "c3", "c2" }) and rows[#rows] == "end" and count19(rows, CELL_SEP) == 2, "c3 moved above c2"
    end },
}
for _, a in ipairs(ACTIONS19) do
  for _, how in ipairs({ "keys", "lua" }) do
    for _, mode in ipairs(MODES17) do
      -- (the cell mode's keys are typed in command mode only)
      if a[how] and not (how == "keys" and mode == "edit") then
        local P = ("W18 `%s` by %s then `:w`, its reply 200 ms late, a hook that waits 500 ms, %s mode: "):format(
          a[1], how == "keys" and "typed keys" or "a call of the API", mode)
        case((P:gsub(": $", "")), {
          run = function(H)
            -- (opened in command mode: the cursor goes to c3, then edit mode where the case is one)
            local buf = open19(H, "command")
            slow_reply19(H, buf, a.method, 200)
            H.CM.goto_cell(buf, 3)
            if mode == "edit" then H.CM.enter_edit(buf) end
            local fired = 0
            hook17(buf, "BufWritePre", function()
              fired = fired + 1
              if fired > 1 then return end
              H.set("rows_in_hook", rows_of(buf))
              vim.wait(500)
              H.set("rows_after_wait", rows_of(buf))
            end)
            H.set("messages_pre", vim.fn.execute("messages"))
            local keys
            if how == "keys" then
              keys = a.keys:gsub("%%d", tostring(buf))
            else
              keys = (":lua require('jupynvim').%s<CR>:w<CR>"):format((a.lua:gsub("%%d", tostring(buf))))
            end
            vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
            H.wait(function() return false end, 300)
            after19(H, buf)
          end,
          verify = function(R, V)
            local set = R.set
            V.chk(P .. "the case ran", R.error == nil and set.rows_now ~= nil, tostring(R.error))
            clean19(P, R, V)
            local ids, src = disk_cells19(V, set.path)
            local ok, what = a.check(ids, src, set.rows_now or {})
            V.chk(P .. "the action landed before the save: " .. what .. ", in the rows and in the .ipynb", ok, V.dump({ ids, set.rows_now }))
            V.chk(P .. "the rows did not change while the hook waited (the cells were drawn before the first event)",
                  set.rows_in_hook ~= nil and vim.deep_equal(set.rows_in_hook, set.rows_after_wait), V.dump({ set.rows_in_hook, set.rows_after_wait }))
            V.chk(P .. "the cell mode and the buffer's 'modifiable' are what they were",
                  set.mode_now == mode and set.modifiable_now == (mode == "edit"), V.dump({ set.mode_now, set.modifiable_now }))
          end,
        })
      end
    end
  end
end

-- ── W19 :wall on two notebooks, and a hook that writes another notebook ──
for _, mode in ipairs(MODES17) do
  case("W19 :wall on two notebooks, a hook that waits and sets c3 [" .. mode .. " mode]", {
    run = function(H)
      local bufs = {}
      for i, name in ipairs({ "A", "B" }) do
        if i == 2 then vim.cmd("tabnew") end
        local buf = H.open(H.nb(SRC19, name))
        H.set("path" .. name, vim.api.nvim_buf_get_name(buf))
        bufs[i] = buf
        -- an edit typed in each
        H.CM.enter_edit(buf)
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "x = 1  # typed" })
        if mode == "command" then H.CM.enter_command(buf) end
        H.set("before" .. name, rows_of(buf))
      end
      local fired = {}
      vim.api.nvim_create_autocmd("BufWritePre", {
        group = vim.api.nvim_create_augroup("save_spec_h19", { clear = true }), pattern = "*",
        callback = function(a)
          if a.buf ~= bufs[1] and a.buf ~= bufs[2] then return end
          local name = a.buf == bufs[1] and "A" or "B"
          fired[name] = (fired[name] or 0) + 1
          local c3 = H.cell_rows(a.buf).c3.start
          H.set("frames_a" .. name, frames19(a.buf))
          O.arrive(a.buf, 1, "one\ntwo\nthree\n")
          vim.wait(200)
          H.set("frames_b" .. name, frames19(a.buf))
          H.set("held" .. name, held19(a.buf))
          vim.api.nvim_buf_set_lines(a.buf, c3, c3 + 1, false, { "z = 3  # hook" })
        end,
      })
      H.set("messages_pre", vim.fn.execute("messages"))
      local ok, err = pcall(vim.cmd, "wall")
      H.set("ok", ok)
      H.set("err", (not ok) and tostring(err) or nil)
      for i, name in ipairs({ "A", "B" }) do
        H.set("rows_now" .. name, rows_of(bufs[i]))
        H.set("settled" .. name, O.settled(bufs[i], 5000))
      end
      H.wait(function() return false end, 150)
      for i, name in ipairs({ "A", "B" }) do
        H.set("rows_settled" .. name, rows_of(bufs[i]))
        H.set("disk" .. name, H.disk(H.set_values["path" .. name]))
        H.set("held_now" .. name, held19(bufs[i]))
      end
      H.set("fired", fired)
      H.set("messages", vim.fn.execute("messages"))
      H.set("lua_log", (function()
        local f = io.open(require("jupynvim.log").path())
        local t = f and f:read("*a") or ""
        if f then f:close() end
        return t
      end)())
    end,
    verify = function(R, V)
      local P = "W19 :wall " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. ":wall did not raise", set.ok == true, tostring(set.err))
      clean19(P, R, V)
      for _, name in ipairs({ "A", "B" }) do
        local hooked = rows19({ x = "x = 1  # typed", out = ONE19, z = "z = 3  # hook" })
        V.chk(P .. name .. ": the hook ran once, with the clock held (no frame in its wait), and gave the hold back",
              (set.fired or {})[name] == 1 and set["frames_a" .. name] == set["frames_b" .. name] and set["held" .. name] == true
              and set["held_now" .. name] == false, V.dump({ set.fired, set["frames_a" .. name], set["frames_b" .. name], set["held" .. name], set["held_now" .. name] }))
        -- (the notebook written last: the first one's clock runs again once its own save is over, in the wait of the second's)
        if name == "B" then
          V.chk(P .. name .. ": right after :wall the rows are the typed rows with the hook's row and the output still `one`",
                vim.deep_equal(set["rows_now" .. name], hooked), V.dump(set["rows_now" .. name]))
        end
        V.chk(P .. name .. ": drawn once the clock has run: `one`, `two`, `three`, the hook's row kept",
              set["settled" .. name] == true and vim.deep_equal(set["rows_settled" .. name],
                rows19({ x = "x = 1  # typed", out = { "  one", "  two", "  three" }, z = "z = 3  # hook" })), V.dump(set["rows_settled" .. name]))
        local d = set["disk" .. name] or {}
        V.chk(P .. name .. ": the .ipynb has the typed row, the hook's row and c2's hard break",
              d.c1 == "x = 1  # typed\ny = 2" and d.c3 == "z = 3  # hook" and d.c2 == "notes  \nend", V.dump(d))
      end
    end,
  })
end

case("W19 a hook on A that writes B inside A's event: the holds nest", {
  run = function(H)
    local bufs = {}
    for i, name in ipairs({ "A", "B" }) do
      if i == 2 then vim.cmd("tabnew") end
      local buf = H.open(H.nb(SRC19, name))
      H.set("path" .. name, vim.api.nvim_buf_get_name(buf))
      bufs[i] = buf
      H.CM.enter_edit(buf)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "x = 1  # typed" })
    end
    local seen = {}
    vim.api.nvim_create_autocmd("BufWritePre", {
      group = vim.api.nvim_create_augroup("save_spec_h19n", { clear = true }), pattern = "*",
      callback = function(a)
        if a.buf ~= bufs[1] and a.buf ~= bufs[2] then return end
        local name = a.buf == bufs[1] and "A" or "B"
        local c3 = H.cell_rows(a.buf).c3.start
        seen[#seen + 1] = name .. ":in:" .. tostring(held19(bufs[1])) .. tostring(held19(bufs[2]))
        H.set("frames_a" .. name, frames19(a.buf))
        O.arrive(a.buf, 1, "one\ntwo\nthree\n")
        if name == "A" then
          -- (:write of another notebook cannot start from a hook: Neovim runs no BufWriteCmd inside an autocmd, E676;
          -- the plugin's own write is what its code calls then, lsp/format.lua)
          vim.api.nvim_buf_call(bufs[2], function() H.J._bufwrite(bufs[2], "nb") end)
          seen[#seen + 1] = "A:after-B-write:" .. tostring(held19(bufs[1])) .. tostring(held19(bufs[2]))
        end
        vim.wait(200)
        H.set("frames_b" .. name, frames19(a.buf))
        vim.api.nvim_buf_set_lines(a.buf, c3, c3 + 1, false, { "z = 3  # hook" })
      end,
    })
    H.set("messages_pre", vim.fn.execute("messages"))
    vim.api.nvim_set_current_buf(bufs[1])
    local ok, err = pcall(vim.cmd, "write")
    H.set("ok", ok)
    H.set("err", (not ok) and tostring(err) or nil)
    for i, name in ipairs({ "A", "B" }) do
      H.set("rows_now" .. name, rows_of(bufs[i]))
      H.set("settled" .. name, O.settled(bufs[i], 5000))
    end
    H.wait(function() return false end, 150)
    for i, name in ipairs({ "A", "B" }) do
      H.set("rows_settled" .. name, rows_of(bufs[i]))
      H.set("disk" .. name, H.disk(H.set_values["path" .. name]))
    end
    H.set("seen", seen)
    -- the count: two holds, one release, still held; the second release gives it back
    local F = require("jupynvim.notebook.frame")
    F.hold(bufs[1])
    F.hold(bufs[1])
    F.release(bufs[1])
    local mid = F.held(bufs[1])
    F.release(bufs[1])
    H.set("count", { mid, F.held(bufs[1]) })
    H.set("messages", vim.fn.execute("messages"))
    H.set("lua_log", (function()
      local f = io.open(require("jupynvim.log").path())
      local t = f and f:read("*a") or ""
      if f then f:close() end
      return t
    end)())
  end,
  verify = function(R, V)
    local P = "W19 nested: "
    local set = R.set
    V.chk(P .. ":write did not raise", set.ok == true, tostring(set.err))
    clean19(P, R, V)
    V.chk(P .. "A held while B's event ran inside A's hook and B's hold given back when B's write returned",
          vim.deep_equal(set.seen, { "A:in:truefalse", "B:in:truetrue", "A:after-B-write:truefalse" }), V.dump(set.seen))
    for _, name in ipairs({ "A", "B" }) do
      V.chk(P .. name .. ": no frame ran in its hook's wait", set["frames_a" .. name] == set["frames_b" .. name], V.dump({ set["frames_a" .. name], set["frames_b" .. name] }))
      -- (B's own save ended inside A's hook: its clock runs again in the rest of A's wait)
      if name == "A" then
        V.chk(P .. name .. ": right after the write the output is still `one`, the hook's row is there",
              vim.deep_equal(set["rows_now" .. name], rows19({ x = "x = 1  # typed", out = ONE19, z = "z = 3  # hook" })), V.dump(set["rows_now" .. name]))
      end
      V.chk(P .. name .. ": drawn once the clock has run",
            set["settled" .. name] == true and vim.deep_equal(set["rows_settled" .. name],
              rows19({ x = "x = 1  # typed", out = { "  one", "  two", "  three" }, z = "z = 3  # hook" })), V.dump(set["rows_settled" .. name]))
      local d = set["disk" .. name] or {}
      V.chk(P .. name .. ": the .ipynb has the typed row and the hook's row", d.c1 == "x = 1  # typed\ny = 2" and d.c2 == "notes  \nend"
            and d.c3 == "z = 3  # hook", V.dump(d))
    end
    V.chk(P .. "holds are counted: two holds and one release are held, the second release gives it back", vim.deep_equal(set.count, { true, false }), V.dump(set.count))
  end,
})

-- ── W20 a real kernel prints while a hook waits ──
local STREAM19 = {
  { "code", "import time\nfor i in range(30):\n    print('line', i, flush=True)\n    time.sleep(0.05)", id = "c1" },
  { "markdown", "notes  \nend", id = "c2" },
  { "code", "z = 3", id = "c3" },
}
for _, mode in ipairs(MODES17) do
  case("W20 a real kernel prints 30 lines while a hook waits 1200 ms [" .. mode .. " mode]", {
    run = function(H)
      local path = H.nb(STREAM19)
      local buf = H.open(path)
      local nb = H.NB.get(buf)
      H.set("path", path)
      H.set("buf", buf)
      local started
      H.J.start_kernel(buf, nil, { on_done = function(err) started = err or true end })
      H.wait(function() return started ~= nil end, 90000)
      H.set("started", started == true)
      H.wait(function() return nb.kernel_started == true end, 30000)
      if mode == "edit" then H.CM.enter_edit(buf) end
      H.set("mode_before", H.CM.mode(buf))
      local fired = 0
      hook17(buf, "BufWritePre", function()
        fired = fired + 1
        if fired > 1 then return end
        local st = nb.cell_state["c1"]
        H.set("state_at_hook", st and st.exec_state)
        H.set("frames_a", frames19(buf))
        vim.wait(1200)
        H.set("frames_b", frames19(buf))
        H.set("held_in_hook", held19(buf))
        local c3 = H.cell_rows(buf).c3.start
        vim.api.nvim_buf_set_lines(buf, c3, c3 + 1, false, { "z = 3  # hook" })
      end)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      H.J.run_cell(buf)
      -- (until the kernel runs it: a fixed 400 ms left it queued on the macOS runner, whose timers and CPUs are slow;
      -- its 30 lines take 1.5 s from there, so they print while the hook waits)
      H.wait(function() return nb.cell_state["c1"] ~= nil and nb.cell_state["c1"].exec_state == "busy" end, 30000)
      H.set("state_at_save", nb.cell_state["c1"] and nb.cell_state["c1"].exec_state)
      save19(H, buf)
      -- the run ends
      H.wait(function()
        local st = nb.cell_state["c1"]
        return st and st.exec_state == "idle" and #(nb.cells[1].outputs or {}) > 0
      end, 30000)
      O.settled(buf, 5000)
      H.wait(function() return false end, 200)
      local R = H.cell_rows(buf)
      local rows = rows_of(buf)
      local out = 0
      local r = R.c1
      for i = r.stop + 1, #rows do
        if rows[i] == CELL_SEP then break end
        if rows[i]:find("^  line %d+$") then out = out + 1 end
      end
      H.set("out_rows", out)
      H.set("rows_end", rows)
      H.set("disk", H.disk(path))
      H.set("lua_log2", (function()
        local f = io.open(require("jupynvim.log").path())
        local t = f and f:read("*a") or ""
        if f then f:close() end
        return t
      end)())
    end,
    verify = function(R, V)
      local P = "W20 " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the kernel started and was running the cell when the save began and while the hook waited",
            set.started == true and set.state_at_save == "busy" and set.state_at_hook == "busy", V.dump({ set.started, set.state_at_save, set.state_at_hook }))
      V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
      clean19(P, R, V)
      local said2 = {}
      for line in (set.lua_log2 or ""):gmatch("[^\n]*savehooks:[^\n]*") do said2[#said2 + 1] = line:sub(1, 300) end
      V.chk(P .. "the log holds no `savehooks:` line after the run ended", #said2 == 0, V.dump(said2))
      V.chk(P .. "the frame clock was held while the hook waited", set.frames_a == set.frames_b and set.held_in_hook == true,
            V.dump({ set.frames_a, set.frames_b, set.held_in_hook }))
      V.chk(P .. "the hook's row is in the buffer", vim.tbl_contains(set.rows_end or {}, "z = 3  # hook"), V.dump(set.rows_end))
      V.chk(P .. "the hook's row is in the .ipynb", (set.disk or {}).c3 == "z = 3  # hook" and (set.disk or {}).c2 == "notes  \nend", V.dump(set.disk))
      V.chk(P .. "the 30 lines of the run are the cell's output rows at the end", set.out_rows == 30, tostring(set.out_rows))
      mode19(P, R, V, mode)
    end,
  })
end

-- ── probes: the writers no wait reaches, and the controls ──
for _, mode in ipairs(MODES17) do
  case("W16 probe: _refresh_notebooks_soon and the WinEnter refresh inside a hook change no row [" .. mode .. " mode]", {
    run = function(H)
      local buf = open19(H, mode)
      local fired = 0
      hook17(buf, "BufWritePre", function()
        fired = fired + 1
        if fired > 1 then return end
        H.set("tick_a", vim.api.nvim_buf_get_changedtick(buf))
        H.set("rows_a", rows_of(buf))
        H.J._refresh_notebooks_soon()
        vim.api.nvim_exec_autocmds("WinEnter", {})
        vim.wait(300)
        H.set("tick_b", vim.api.nvim_buf_get_changedtick(buf))
        H.set("rows_b", rows_of(buf))
        H.set("modifiable_b", vim.bo[buf].modifiable)
      end)
      save19(H, buf)
    end,
    verify = function(R, V)
      local P = "W16 probe refresh " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "the hook ran", set.tick_a ~= nil and set.ok == true, tostring(set.err))
      V.chk(P .. "rows and changedtick are the same after the refreshes (extmarks only)",
            set.tick_a == set.tick_b and vim.deep_equal(set.rows_a, set.rows_b), V.dump({ set.tick_a, set.tick_b }))
      clean19(P, R, V)
      mode19(P, R, V, mode)
    end,
  })

  case("W16 control: vim.fn.system in a hook is no wait: no frame runs inside it [" .. mode .. " mode]", {
    run = function(H)
      local buf = open19(H, mode)
      local fired = 0
      hook17(buf, "BufWritePre", function()
        fired = fired + 1
        if fired > 1 then return end
        H.set("frames_a", frames19(buf))
        O.arrive(buf, 1, "one\ntwo\nthree\n")
        vim.fn.system({ "sleep", "0.3" })
        H.set("frames_b", frames19(buf))
        H.set("rows_in_hook", rows_of(buf))
      end)
      save19(H, buf)
    end,
    verify = function(R, V)
      local P = "W16 control system " .. mode .. " mode: "
      local set = R.set
      V.chk(P .. "no frame ran in the hook after vim.fn.system and its rows are the rows before",
            set.frames_a ~= nil and set.frames_a == set.frames_b and vim.deep_equal(set.rows_in_hook, set.before), V.dump({ set.frames_a, set.frames_b, set.rows_in_hook }))
      V.chk(P .. "the outputs are drawn once the event is over", vim.deep_equal(set.rows_settled, rows19({ out = { "  one", "  two", "  three" } })), V.dump(set.rows_settled))
      clean19(P, R, V)
    end,
  })
end

case("W16 probe: willSaveWaitUntil with outputs that arrived before the save (W3's shape)", {
  run = function(H)
    local name = H.fake("text", { "--save", "--willsave" })
    local path = H.nb(SRC19)
    local buf = H.open(path)
    H.set("path", path)
    H.set("buf", buf)
    H.client(buf, name)
    H.set("before", rows_of(buf))
    H.set("mode_before", H.CM.mode(buf))
    -- the outputs arrive and the save follows at once: the frame of the arrival is still on its way when the
    -- request of the server's willSaveWaitUntil spins the loop
    O.arrive(buf, 1, "one\ntwo\nthree\n")
    save19(H, buf)
    H.set("disk", H.disk(path))
  end,
  verify = function(R, V)
    local P = "W16 probe willSaveWaitUntil: "
    local set = R.set
    V.chk(P .. "the save ran and the server was asked", set.ok == true and V.count(set.fake_log, "textDocument/willSaveWaitUntil") == 1, tostring(set.err))
    local d = set.disk or {}
    V.chk(P .. "the server's edit is in the file (the header row above c1's code) and c2's hard break is kept",
          (d.c1 or ""):find("^# willsave\n") ~= nil or (d.c1 or ""):find("^# saved\n") ~= nil, V.dump(d))
    V.chk(P .. "c2's hard break and c3 are as they were", d.c2 == "notes  \nend" and d.c3 == "z = 3", V.dump(d))
    clean19(P, R, V)
    V.chk(P .. "the outputs are drawn once the clock has run", set.settled == true and #set.rows_settled > 9, V.dump(set.rows_settled))
  end,
})


-- ═══════════════════════════════════════════════════════════════════════════
-- Y5 (F19, T21): an asynchronous formatter result is not dropped because outputs were drawn while it ran
-- ═══════════════════════════════════════════════════════════════════════════
-- conform's asynchronous formatters (format({ async = true }) by hand, format_after_save on :w) run on the code view
-- (lsp/format.lua run_cli) and write their result to the code rows. The notebook's output rows are drawn while the
-- formatter runs (it asks for them, as a kernel's event does, and answers 300 ms later): the rows moved but the code
-- did not, so the result is rebased onto the rows now and applied, with no `concurrent modification`. A code row
-- typed while the formatter runs is a real change: conform's message, nothing applied.
local FMT20_ROWS = { x = "x = 1", hook = "y = 2", z = "z = 3", out = { "  one", "  two", "  three" } }

-- the child: a formatter `latefmt` that asks for outputs in c1, then answers 300 ms late (after `hook(buf)`, when given)
local function late_formatter(buf_of, hook)
  return {
    format = function(_, _, lines, callback)
      local buf = buf_of()
      O.arrive(buf, 1, "one\ntwo\nthree\n")
      vim.defer_fn(function()
        if hook then hook(buf) end
        local out = {}
        for i, line in ipairs(lines) do
          local name, value = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
          out[i] = name and (name .. " = " .. value) or line
        end
        callback(nil, out)
      end, 300)
    end,
  }
end

-- the parent: nothing said about a concurrent modification, anywhere
local function no_conflict20(P, R, V)
  local set = R.set
  local said = V.dump(R.notes) .. (set.messages or "") .. (set.lua_log or "")
  V.chk(P .. "no `concurrent modification` in the notifications, :messages or the log", not said:find("concurrent modification", 1, true), said:sub(1, 300))
  V.chk(P .. "no ERROR or WARN is said", #V.level_notes(R, vim.log.levels.WARN) == 0, V.dump(R.notes))
end

for _, mode in ipairs(MODES17) do
  for _, typed in ipairs({ false, true }) do
    if not typed or mode == "edit" then
      local what = typed and "control: a code row typed while it runs" or "outputs arrive while it runs"
      case(("Y5 conform.format({ async = true }) by hand, %s [%s mode]"):format(what, mode), {
        run = function(H)
          local buf_of
          local conform = H.conform({
            formatters_by_ft = { python = { "latefmt" } },
            formatters = {
              latefmt = late_formatter(function() return buf_of end, typed and function(buf)
                vim.bo[buf].modifiable = true
                local r = H.cell_rows(buf).c3.start
                vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z = 33" })
              end or nil),
            },
          })
          local path = H.nb(SRC19F)
          local buf = H.open(path)
          buf_of = buf
          if mode == "edit" then H.CM.enter_edit(buf) end
          H.set("path", path)
          H.set("before", rows_of(buf))
          local done, cerr, cdid = false, nil, nil
          conform.format({ bufnr = buf, async = true, timeout_ms = 3000 }, function(err, did)
            cerr, cdid, done = err, did, true
          end)
          H.set("started_rows", rows_of(buf))
          H.wait(function() return done end, 4000)
          H.set("done", done)
          if cerr == nil then cerr = false end
          H.set("cb_err", cerr)
          H.set("cb_did", cdid or false)
          after19(H, buf)
        end,
        verify = function(R, V)
          local P = ("Y5 format async by hand, %s, %s mode: "):format(what, mode)
          local set = R.set
          V.chk(P .. "the notebook opened with its rows", vim.deep_equal(set.before, rows19({ x = "x=1", hook = "y=2", out = ONE19, z = "z=3" })),
                V.dump(set.before))
          V.chk(P .. "the callback was called", set.done == true)
          if typed then
            V.chk(P .. "conform's message: the result is discarded for a concurrent modification and nothing is applied",
                  type(set.cb_err) == "string" and set.cb_err:find("concurrent modification", 1, true) ~= nil
                  and set.cb_did == false, V.dump({ set.cb_err, set.cb_did }))
            V.chk(P .. "the code is as typed: `x=1` and `y=2` unformatted, c3 `z = 33`",
                  vim.deep_equal(set.rows_settled, rows19({ x = "x=1", hook = "y=2", z = "z = 33", out = { "  one", "  two", "  three" } })),
                  V.dump(set.rows_settled))
          else
            V.chk(P .. "the callback got no error and did edit", set.cb_err == false and set.cb_did == true, V.dump({ set.cb_err, set.cb_did }))
            V.chk(P .. "c1 and c3 are formatted, the output rows drawn meanwhile are where they are, no other row changed",
                  vim.deep_equal(set.rows_settled, rows19(FMT20_ROWS)), V.dump(set.rows_settled))
            no_conflict20(P, R, V)
          end
        end,
      })
    end
  end
end

-- a range (conform's range option: rows of the buffer when the call was made): the rows move with the output
-- rows drawn meanwhile, so the range is moved with them and only c3 is formatted
for _, mode in ipairs(MODES17) do
  case(("Y5 conform.format({ async = true, range }) by hand over c3's row, outputs arrive while it runs [%s mode]"):format(mode), {
    run = function(H)
      local buf_of
      local conform = H.conform({
        formatters_by_ft = { python = { "latefmt" } },
        formatters = { latefmt = late_formatter(function() return buf_of end) },
      })
      local path = H.nb(SRC19F)
      local buf = H.open(path)
      buf_of = buf
      if mode == "edit" then H.CM.enter_edit(buf) end
      H.set("before", rows_of(buf))
      local zrow = H.cell_rows(buf).c3.start + 1
      local done, cerr, cdid = false, nil, nil
      conform.format({ bufnr = buf, async = true, timeout_ms = 3000, range = { start = { zrow, 0 }, ["end"] = { zrow, 3 } } },
        function(err, did) cerr, cdid, done = err, did, true end)
      H.wait(function() return done end, 4000)
      H.set("done", done)
      if cerr == nil then cerr = false end
      H.set("cb_err", cerr)
      H.set("cb_did", cdid or false)
      after19(H, buf)
    end,
    verify = function(R, V)
      local P = ("Y5 format async by hand over c3's row, outputs arrive while it runs, %s mode: "):format(mode)
      local set = R.set
      V.chk(P .. "the callback got no error and did edit", set.done == true and set.cb_err == false and set.cb_did == true, V.dump({ set.cb_err, set.cb_did }))
      V.chk(P .. "c3 is formatted, c1 is not (outside the range), the output rows drawn meanwhile are where they are",
            vim.deep_equal(set.rows_settled, rows19({ x = "x=1", hook = "y=2", z = "z = 3", out = { "  one", "  two", "  three" } })),
            V.dump(set.rows_settled))
      no_conflict20(P, R, V)
    end,
  })
end

for _, mode in ipairs(MODES17) do
  for _, typed in ipairs({ false, true }) do
    if not typed or mode == "edit" then
      local what = typed and "control: a code row typed while it runs" or "outputs arrive while it runs"
      case(("Y5 conform format_after_save on :w, %s [%s mode]"):format(what, mode), {
        run = function(H)
          local buf_of
          H.conform({
            formatters_by_ft = { python = { "latefmt" } },
            formatters = {
              latefmt = late_formatter(function() return buf_of end, typed and function(buf)
                vim.bo[buf].modifiable = true
                local r = H.cell_rows(buf).c3.start
                vim.api.nvim_buf_set_lines(buf, r, r + 1, false, { "z = 33" })
              end or nil),
            },
            format_after_save = function() return { lsp_format = "never" }, function(err) if err == nil then err = false end H.set("cb_err", err) end end,
          })
          local path = H.nb(SRC19F)
          local buf = H.open(path)
          buf_of = buf
          if mode == "edit" then H.CM.enter_edit(buf) end
          H.set("path", path)
          H.set("before", rows_of(buf))
          local ok, err = pcall(vim.cmd, "write")
          H.set("ok", ok)
          H.set("err", (not ok) and tostring(err) or nil)
          -- the formatter runs after the save and the notebook is written again
          H.wait(function() return H.set_values.cb_err ~= nil end, 5000)
          H.wait(function() return false end, 400)
          after19(H, buf)
          H.set("disk", H.disk(path))
          H.set("modified_end", vim.bo[buf].modified)
        end,
        verify = function(R, V)
          local P = ("Y5 format_after_save, %s, %s mode: "):format(what, mode)
          local set = R.set
          V.chk(P .. ":w did not raise", set.ok == true, tostring(set.err))
          local d = set.disk or {}
          if typed then
            V.chk(P .. "conform's message: discarded for a concurrent modification, nothing is applied",
                  type(set.cb_err) == "string" and set.cb_err:find("concurrent modification", 1, true) ~= nil, V.dump(set.cb_err))
            V.chk(P .. "the code is as typed: `x=1` and `y=2` unformatted",
                  vim.deep_equal(set.rows_settled, rows19({ x = "x=1", hook = "y=2", z = "z = 33", out = { "  one", "  two", "  three" } })),
                  V.dump(set.rows_settled))
          else
            V.chk(P .. "the callback got no error", set.cb_err == false, V.dump(set.cb_err))
            V.chk(P .. "c1 and c3 are formatted, the output rows drawn meanwhile are where they are, no other row changed",
                  vim.deep_equal(set.rows_settled, rows19(FMT20_ROWS)), V.dump(set.rows_settled))
            V.chk(P .. "the notebook on disk holds the formatted code and c2's hard break, and the buffer is saved",
                  d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3" and d.c2 == "notes  \nend" and set.modified_end == false,
                  V.dump({ d, set.modified_end }))
            no_conflict20(P, R, V)
          end
        end,
      })
    end
  end
end


-- ═══════════════════════════════════════════════════════════════════════════
-- B14: the save events cost a write at most 0.1 ms
-- ═══════════════════════════════════════════════════════════════════════════
case("B14 the save events", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    -- the backend call stubbed: a write is the plugin's own work and nothing else
    H.J._save = function() return true end
    local N = 1000
    local function median(t)
      table.sort(t)
      return t[math.ceil(#t / 2)]
    end
    local function run(events)
      local t = {}
      H.J._save_events[buf] = events == false and true or nil
      for i = 1, N do
        local t0 = vim.uv.hrtime()
        H.J._bufwrite(buf, "nb")
        t[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      H.J._save_events[buf] = nil
      return median(t)
    end
    run(true)
    local with, without = run(true), run(false)
    H.set("with_ms", with)
    H.set("without_ms", without)
    H.set("loadavg", (vim.uv.loadavg()))
    H.set("cpus", vim.uv.available_parallelism())
  end,
  verify = function() end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- B15: the guard of a save hook
-- ═══════════════════════════════════════════════════════════════════════════
-- 100 cells and about 2,000 rows (every row ends in spaces), a BufWritePre autocmd that changes nothing: the snapshot
-- adds at most 0.5 ms to a write; a hook that trims every row: the guard (HK.protect) takes at most 10 ms
case("B15 the guard of a save hook", {
  run = function(H)
    local cells = {}
    for i = 1, 100 do
      local t = {}
      if i % 5 == 0 then
        for k = 1, 20 do t[k] = ("md %d line %d  "):format(i, k) end
        cells[i] = { "markdown", table.concat(t, "\n"), id = "c" .. i }
      else
        for k = 1, 18 do t[k] = ("v%d_%d = %d  "):format(i, k, k) end
        cells[i] = { "code", table.concat(t, "\n"), id = "c" .. i,
                     outputs = (i % 4 == 0) and { { output_type = "stream", name = "stdout", text = "o1  \no2  \n" } } or nil }
      end
    end
    local buf = open17(H, "edit", cells, "big")
    H.set("rows", #rows_of(buf))
    local HK = require("jupynvim.lsp.savehooks")
    local N = 300
    local function median(t)
      table.sort(t)
      return t[math.ceil(#t / 2)]
    end
    -- what HK.fire adds around the autocmds (a function that fires nothing stands for them): with no hook but the
    -- plugin's own, and with a BufWritePre autocmd that changes nothing; `cold`: an edit since the last write, so
    -- the cell ranges are built again
    local function fires(n, cold)
      local t = {}
      for i = 1, n do
        if cold then
          local l = vim.api.nvim_buf_get_lines(buf, 0, 1, false)
          vim.api.nvim_buf_set_lines(buf, 0, 1, false, l)
        end
        local t0 = vim.uv.hrtime()
        HK.fire(buf, "BufWritePre", function() return true end)
        t[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(t)
    end
    fires(50)
    local base, base_cold = fires(N), fires(N, true)
    vim.api.nvim_create_autocmd("BufWritePre", {
      group = vim.api.nvim_create_augroup("save_spec_noop", { clear = true }), pattern = "*", callback = function() end,
    })
    fires(50)
    local with, with_cold = fires(N), fires(N, true)
    H.set("snap_ms", with - base)
    H.set("snap_cold_ms", with_cold - base_cold)
    H.set("base_ms", base)
    -- a real write with that autocmd and without it (the backend call stubbed), for the record
    H.J._save = function() return true end
    local function writes(n)
      local t = {}
      for i = 1, n do
        local t0 = vim.uv.hrtime()
        H.J._bufwrite(buf, "nb")
        t[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(t)
    end
    writes(30)
    H.set("write_with_ms", writes(100))
    vim.api.nvim_clear_autocmds({ group = "save_spec_noop" })
    writes(30)
    H.set("write_without_ms", writes(100))
    -- a hook that trims every row (the trailing-whitespace snippet, in an undo step of its own as at a save): the
    -- guard, alone (it puts back the rows outside the code cells, takes the undo history back to the state before
    -- the hook and makes the change of the code rows again as one step)
    local orig = rows_of(buf)
    local trimmed = {}
    for i, l in ipairs(orig) do trimmed[i] = trim17(l) end
    local ts = {}
    local last
    local expect_back = 0
    for i, l in ipairs(orig) do
      if trimmed[i] ~= l and not l:find("^v%d+_%d+ = %d+  $") then expect_back = expect_back + 1 end
    end
    H.set("expect_back", expect_back)
    for i = 1, 40 do
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, orig)
      vim.cmd("let &undolevels = &undolevels")
      local snap = HK.snapshot(buf)
      vim.cmd([[silent keeppatterns %s/\s\+$//e]])
      local t0 = vim.uv.hrtime()
      last = { HK.protect(buf, snap, "BufWritePre") }
      ts[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    H.set("protect_ms", median(ts))
    H.set("put_back", last[1])
    local after = rows_of(buf)
    local right = #after == #orig
    for i, l in ipairs(after) do
      local was_code = l:find("^v%d+_%d+ = %d+$") ~= nil
      if was_code then right = right and l == trimmed[i] else right = right and l == orig[i] end
    end
    H.set("protect_right", right)
    H.set("loadavg", (vim.uv.loadavg()))
    H.set("cpus", vim.uv.available_parallelism())
  end,
  verify = function(R, V)
    V.chk("B15 the notebook has 100 cells and about 2,000 rows", (R.set.rows or 0) >= 1900 and R.set.rows <= 2200, tostring(R.set.rows))
    V.chk("B15 the guard put the rows outside the code cells back and kept the trimmed code rows",
          R.set.protect_right == true and R.set.put_back == R.set.expect_back and (R.set.expect_back or 0) > 400,
          V.dump({ R.set.protect_right, R.set.put_back, R.set.expect_back }))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- B24 (T22): the rename window around one event of a remote notebook with no hook (both renames, the alternate file put
-- back, the leftover buffer wiped, the folder check) takes at most 1 ms (median of 1,000 events); the entry of a local
-- notebook's event adds at most 0.01 ms
-- ═══════════════════════════════════════════════════════════════════════════
case("B24 the rename window of a save event", {
  run = function(H)
    local path = H.nb()
    local buf = H.open(path)
    local nb = H.NB.get(buf)
    local other = H.dir .. "/other.txt"
    local f = assert(io.open(other, "w"))
    f:write("o\n")
    f:close()
    vim.cmd("edit " .. vim.fn.fnameescape(other))
    vim.cmd("buffer " .. buf)
    local N = 1000
    local function median(t)
      table.sort(t)
      return t[math.ceil(#t / 2)]
    end
    local function timed(fn)
      local t = {}
      for i = 1, N do
        local t0 = vim.uv.hrtime()
        fn()
        t[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(t)
    end
    -- (a call this short is under the clock's step: each sample is the mean of `k` calls)
    local function timed_each(fn, k)
      local t = {}
      for i = 1, N do
        local t0 = vim.uv.hrtime()
        for _ = 1, k do fn() end
        t[i] = (vim.uv.hrtime() - t0) / 1e6 / k
      end
      return median(t)
    end
    local function noop() return true end
    local function around() return H.J._around_save_event(buf, noop) end
    local nbufs = #vim.api.nvim_list_bufs()
    local alt = vim.fn.bufnr("#")
    local name0 = vim.api.nvim_buf_get_name(buf)
    local shown0 = vim.fn.bufname(buf)
    -- (outside a write command's autocmd, as here, a rename fires the events of a renamed, new and wiped buffer unless
    -- they are ignored: none may reach a user's autocmd)
    local bufevents = {}
    vim.api.nvim_create_autocmd({ "BufFilePre", "BufFilePost", "BufNew", "BufAdd", "BufDelete", "BufUnload", "BufWipeout",
                                  "BufHidden", "BufReadPost", "FileType", "DirChanged", "BufEnter", "BufLeave", "BufWinEnter",
                                  "BufWinLeave", "WinEnter", "WinLeave", "WinNew", "WinClosed" }, {
      group = vim.api.nvim_create_augroup("save_spec_b24_events", { clear = true }),
      callback = function(a) bufevents[a.event] = (bufevents[a.event] or 0) + 1 end,
    })
    H.set("bufevents", bufevents)
    around()
    noop()
    H.set("bare_ms", timed_each(noop, 100))
    H.set("local_ms", timed_each(around, 100))
    -- (a notebook of this machine given a remote's alias: the window is made the same way)
    nb.alias = "stub"
    around()
    H.set("remote_ms", timed(around))
    nb.alias = nil
    H.set("name_kept", vim.api.nvim_buf_get_name(buf) == name0 and vim.fn.bufname(buf) == shown0 and next(H.J._renamed) == nil)
    H.set("buffers_kept", #vim.api.nvim_list_bufs() == nbufs)
    H.set("alt_kept", vim.fn.bufnr("#") == alt)
    H.set("loadavg", (vim.uv.loadavg()))
    H.set("cpus", vim.uv.available_parallelism())
  end,
  verify = function(R, V)
    V.chk("B24 after 2,000 windows the buffer has its name (and is out of the table of the renamed), the buffer list and the alternate file are as before",
          R.set.name_kept == true and R.set.buffers_kept == true and R.set.alt_kept == true,
          V.dump({ R.set.name_kept, R.set.buffers_kept, R.set.alt_kept }))
    V.chk("B24 no buffer event reached an autocmd in 2,000 windows", next(R.set.bufevents or {}) == nil, V.dump(R.set.bufevents))
    V.chk(("B24 the medians of 1,000 events (ms): the window %.5f, the entry for a local notebook %.5f, the bare call %.5f")
            :format(R.set.remote_ms or -1, R.set.local_ms or -1, R.set.bare_ms or -1), true)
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
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function read_file(p)
  local f = io.open(p)
  if not f then return nil end
  local t = f:read("*a")
  f:close()
  return t
end

local function disk(path)
  local t = read_file(path)
  local ok, j = pcall(vim.json.decode, t or "")
  local out = {}
  if ok and type(j) == "table" and j.cells then
    for _, c in ipairs(j.cells) do out[c.id] = type(c.source) == "table" and table.concat(c.source) or c.source end
  end
  return out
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

-- the requests and notifications the fake server received, in order
local function received(log, method)
  local out = {}
  for _, r in ipairs(records(log)) do
    local m = r.msg
    if r.dir == "in" and m and m.method and (method == nil or m.method == method) then out[#out + 1] = m end
  end
  return out
end

-- the methods appear in this order in the log (each at least once)
local function in_order(log, methods)
  local i = 1
  for _, m in ipairs(received(log)) do
    if m.method == methods[i] then i = i + 1 end
  end
  return i > #methods
end

local V = {
  chk = chk, dump = dump, disk = disk, received = received, order = in_order, read = read_file,
  count = function(log, method) return #received(log, method) end,
}

function V.events_of(R) return R.events end
function V.names(ev)
  local out = {}
  for _, e in ipairs(ev) do out[#out + 1] = e.event end
  return out
end
function V.level_notes(R, level)
  local out = {}
  for _, n in ipairs(R.notes or {}) do
    if (n[2] or vim.log.levels.INFO) >= level then out[#out + 1] = n end
  end
  return out
end

-- the events of a W1 case: once each, in order, for the notebook; the user's edit read by the save
function V.events_once(label, R)
  local ev = V.events_of(R)
  local path = R.set.path
  local real = vim.uv.fs_realpath(path) or path
  chk(label .. ": BufWritePre once, then BufWritePost once", #ev == 2 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost",
      dump(V.names(ev)))
  local function named(e)
    return e and (vim.uv.fs_realpath(e.afile) or e.afile) == real and (vim.uv.fs_realpath(e.amatch) or e.amatch) == real
  end
  chk(label .. ": <afile> and <amatch> are the notebook's name", named(ev[1]) and named(ev[2]),
      dump({ ev[1] and { ev[1].afile, ev[1].amatch }, ev[2] and { ev[2].afile, ev[2].amatch } }))
  chk(label .. ": the file was not written yet when BufWritePre ran, and was when BufWritePost ran",
      ev[1] and ev[1].disk and ev[1].disk.c1 == "x=1\ny=2" and ev[2] and ev[2].disk and ev[2].disk.c1 == "x=1  # hook\ny=2",
      dump({ ev[1] and ev[1].disk, ev[2] and ev[2].disk }))
  local d = disk(path)
  chk(label .. ": the file holds the hook's edit (BufWritePre ran before the buffer was read) and the edit made before it",
      d.c1 == "x=1  # hook\ny=2" and d.m2 == "# notes" and d.c3 == "z=3  \nprint(z)", dump(d))
  chk(label .. ": the buffer was not saved before BufWritePost (still modified at BufWritePre, saved at BufWritePost)",
      ev[1] and ev[1].modified == true and ev[2] and ev[2].modified == false, dump({ ev[1] and ev[1].modified, ev[2] and ev[2].modified }))
  chk(label .. ": no error said", #V.level_notes(R, vim.log.levels.WARN) == 0, dump(R.notes))
end

local ONLY = vim.env.JNV_SAVE_ONLY
local cpus = vim.uv.available_parallelism()
local function load1() return (vim.uv.loadavg()) end

-- the case in a child Neovim, started: wait() gives its result, its events (read as the child wrote them) and what
-- it printed. Cases are independent (a folder, a Neovim, a backend and a fake server each), so a few run at once.
local function start_case(name)
  local dir = ("%s/%s"):format(tmp, name:gsub("[^%w]+", "_"))
  vim.fn.mkdir(dir, "p")
  local proc = vim.system({ "perl", "-e", "alarm 170; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE", "-l", SELF },
    { text = true, cwd = ROOT, env = {
      JNV_SAVE_CASE = name, JNV_SAVE_DIR = dir,
      -- a state and a cache folder of its own: editors that start together make the shared undo folder at the same
      -- moment, which Neovim itself can fail (E5003)
      XDG_STATE_HOME = dir .. "/xdg/state", XDG_CACHE_HOME = dir .. "/xdg/cache",
    } })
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

local JOBS = tonumber(vim.env.JNV_SAVE_JOBS or "") or 3
local selected = {}
for _, name in ipairs(ORDER) do
  if not (ONLY and ONLY ~= "" and not name:find(ONLY)) and not (CASES[name].skip and CASES[name].skip()) then
    selected[#selected + 1] = name
  end
end
local started = {}
-- the cases from `i` on that are due: up to JOBS at once, the timed one never beside another
local function start_ahead(i)
  for j = i, math.min(#selected, i + JOBS - 1) do
    local n = selected[j]
    if n:find("^B1[45] ") or n:find("^B24 ") then break end
    if not started[n] then started[n] = start_case(n) end
  end
end

-- the timed cases: { id, label, limit (ms), value = function(R) (the child's medians), detail }
local TIMED = {
  ["B14 the save events"] = {
    { id = "B14", label = "B14 the save events add at most 0.1 ms to a write", limit = 0.1,
      value = function(R) return (R.set.with_ms or 1e9) - (R.set.without_ms or 0) end,
      detail = function(R) return ("with %.5f without %.5f"):format(R.set.with_ms or -1, R.set.without_ms or -1) end },
  },
  ["B24 the rename window of a save event"] = {
    { id = "B24 remote", limit = 1,
      label = "B24 the rename window around one event of a remote notebook with no hook takes at most 1 ms (median of 1,000 events)",
      value = function(R) return R.set.remote_ms or 1e9 end },
    { id = "B24 local", limit = 0.01,
      label = "B24 the entry of a local notebook's event adds at most 0.01 ms",
      value = function(R) return (R.set.local_ms or 1e9) - (R.set.bare_ms or 0) end,
      detail = function(R) return ("with %.5f without %.5f"):format(R.set.local_ms or -1, R.set.bare_ms or -1) end },
  },
  ["B15 the guard of a save hook"] = {
    { id = "B15 snapshot", limit = 0.5,
      label = "B15 the snapshot for a hook that changes nothing adds at most 0.5 ms to a write (100 cells, 2,000 rows)",
      value = function(R) return R.set.snap_ms or 1e9 end },
    { id = "B15 snapshot cold", limit = 0.5,
      label = "B15 the same, the notebook edited since the last write (the cell ranges built again)",
      value = function(R) return R.set.snap_cold_ms or 1e9 end },
    { id = "B15 guard", limit = 10,
      label = "B15 a hook that trims every row: the guard puts back the rows outside the code cells in at most 10 ms",
      value = function(R) return R.set.protect_ms or 1e9 end },
  },
}

-- judges the figures of timed case `name` (specs) under the plan's load rule; the run again when the load is above the CPU count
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
            ("%s load %.1f on %d CPUs"):format(sp.detail and sp.detail(R) or "", load1(), cpus))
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

for _, name in ipairs(ORDER) do
  if not (ONLY and ONLY ~= "" and not name:find(ONLY)) then
    io.write("-- " .. name .. "\n")
    local skip = CASES[name].skip and CASES[name].skip()
    local idx
    for k, n in ipairs(selected) do if n == name then idx = k end end
    if idx then start_ahead(idx) end
    local R = skip and {} or (started[name] or start_case(name))
    if not skip and type(R) == "function" then R = R() end
    if skip then io.write("  SKIP " .. name .. ": " .. skip .. "\n") end
    if skip then
      -- nothing to check
    elseif TIMED[name] then
      -- a timed check: the child's own medians, judged under the plan's load rule
      chk(name .. ": the case ran to the end in its Neovim", R.error == nil and (R.child_signal or 0) == 0 and next(R.set) ~= nil,
          tostring(R.error) .. " rc=" .. tostring(R.child_rc) .. " " .. (R.out or ""):sub(1, 400))
      local ok, err = xpcall(CASES[name].verify, debug.traceback, R, V)
      if not ok then chk(name .. ": its checks ran to the end", false, err) end
      R = judge(name, R, TIMED[name])
    else
      chk(name .. ": the case ran to the end in its Neovim",
          R.error == nil and (R.child_signal or 0) == 0 and (next(R.set) ~= nil or #R.events > 0),
          tostring(R.error) .. " rc=" .. tostring(R.child_rc) .. " " .. (R.out or ""):sub(1, 400))
      local ok, err = xpcall(CASES[name].verify, debug.traceback, R, V)
      if not ok then chk(name .. ": its checks ran to the end", false, err) end
    end
  end
end

pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred, table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL SAVE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nSAVE: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
