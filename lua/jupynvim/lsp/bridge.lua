-- What each language-server client is told about a notebook.
--
-- Neovim syncs a buffer's rows to every client attached to it. For a notebook
-- that is wrong for any server, so the client object is wrapped once
-- (BR.install, from the client's `on_init` for a server jupynvim starts,
-- from LspAttach for one somebody else started) and everything it sends or
-- gets for a notebook buffer goes through here:
--
--   text mode (a server without notebook support): the server's copy of the
--   notebook is the code view (lsp/codeview.lua), whatever message carries
--   it, in the server's own sync kind:
--     didOpen       the text replaced
--     didChange     one full-text change for a Full server; for an
--                   Incremental server one range change between the code view
--                   last sent and the one now (vim.lsp.sync.compute_diff); at
--                   Neovim's version, and only when the code changed
--     didSave       includeText gets the text the server holds
--     didClose      the state is dropped
--   The server is sent a change only when the notebook's code changes
--   (CV.code_key): a change of output, separator or markdown rows alone
--   sends it nothing, so a cell that prints never keeps a server that waits
--   for a quiet document from checking it, and the text and the version it
--   holds stay those of its last change of code (st.held). What Neovim asks
--   after a change (LspNotify) is asked as after a change that was sent, the
--   list of diagnostics it published is handed to Neovim again on the rows
--   now after each change that moves them, and a change of code is sent
--   within WATCH_MS whatever else changes meanwhile (see "a text-mode notebook
--   while the plugin draws"). Every row between the server and the notebook goes
--   through CV.map (lsp/rowmap.lua): the rows of a request from the layout
--   now to the layout the server holds, the rows an answer names from the
--   layout the server held when the request was sent to the layout now, and
--   the rows of a message of its own (publishDiagnostics, workspace/applyEdit,
--   window/showDocument) from the layout of its version, else the one it
--   holds, to the layout now.
--   An edit that replaces several rows of the code the server holds (one edit
--   for the whole document) is first written as what it changes in those rows
--   (ED.by_hunks), so the rows the plugin drew since are never replaced by it.
--   An edit the bridge hands Neovim is stamped with the buffer, the changedtick
--   and the layout of that moment (ED.stamp, lsp/edits.lua); Neovim may apply it
--   long after (a menu, an input, a resolve), and lsp/init.lua then moves it
--   from the stamp's layout to the layout of the apply (ED.restamp). An item
--   Neovim sends back to a resolve request (a code action picked from its
--   menu, a completion item) is read on the layout of its answer the same way
--   (ED.stamped_layout, the state's comp_lay), never on the layout now.
--   A server's formatting is not asked about the notebook at all but about a
--   format document of its own (lsp/textformat.lua).
--   The diagnostics a server computes only because it saw the code view
--   (a row that is no code row, a cell's displayed last value, the blank-line
--   styles of cells joined into one file, the names an IPython kernel defines
--   and an await at a cell's top level) are dropped before Neovim stores
--   them (BR.filter). A request at a row past the code view's end is answered
--   nil without asking the server.
--
--   notebook mode (a server whose notebookDocumentSync names the notebook,
--   and that the audit did not put in TEXT_MODE): the notebook protocol of
--   lsp/notebook.lua. The server is never sent a textDocument/* message
--   about the notebook: Neovim's didOpen, didChange, didSave and didClose
--   become notebookDocument/didOpen, didChange, didSave and didClose
--   (Neovim's own debounce drives them), a client the bridge meets after
--   Neovim opened the buffer is sent textDocument/didClose and then
--   notebookDocument/didOpen, a request about the buffer's URI never reaches
--   the server as it is (the pull, textDocument/diagnostic, becomes one pull
--   per cell; every other request is translated, below), and the diagnostics
--   a server pushes for a cell are put on the buffer's rows. Neovim's pulls
--   and the requests that follow a change wait for its LspNotify event, which
--   the bridge fires for the message it replaced.
--   A request about a place or the whole of the notebook is translated by
--   lsp/translate.lua: it is sent to the server for the cell(s) it concerns,
--   with cell positions, and the answers are put on the buffer's rows and
--   handed to Neovim's handler once (a position on a markdown cell or an
--   output row is answered nil without asking, and so is a method with no
--   translation, logged once per method). What the server asks of the client
--   (workspace/applyEdit, window/showDocument) is translated the other way
--   in the client's handlers.
--
-- What a server names in an answer or a message of its own (a location, an
-- edit, a symbol, a document to show, diagnostics) goes through TR.place
-- (lsp/translate.lua, TR.cross lists the methods) on the way to Neovim's
-- handler, for every client and every request, the notebook's or any other
-- buffer's: a cell becomes the notebook's rows, a server's own reading of the
-- notebook file on disk (`<notebook>.ipynb#<n>`) and a cell no longer sent are
-- left out, and an edit for a notebook that is not open is not applied (one
-- warning). BR.install_answers(client) does that much alone, for a client that
-- is attached only to other buffers (BR.install does it first); a rename whose
-- edit leaves out a notebook the client holds is completed from the server's
-- own references or definitions (rename_more).
--
-- The document name a server is shown: the buffer's own URI, except for a
-- server that reads a document only when its file name ends in its
-- language's extension (LanguageServer.jl ignores `a.ipynb`: no hover,
-- completion, definition or references at all; the R languageserver
-- resolves nothing across files in it). Such a server is shown the code view
-- as `a.ipynb.jl` or `a.ipynb.R`, next to the notebook, so its includes,
-- sourced files and project still resolve from the notebook's folder; no
-- such file is written. For that client every message is translated both
-- ways: the sync messages and the requests carry that name, and every
-- answer, server request and notification gets the notebook's own URI back
-- (in a location, an edit, a diagnostic, a key of a map, and inside text
-- that names the file), so no `a.ipynb.jl` or `a.ipynb.R` buffer is ever
-- made. The R languageserver also checks a document by reading its file
-- (lintr), which `a.ipynb.R` does not have: it is sent every sync message
-- twice, for `a.ipynb.R` and for a twin under `a.ipynb`, and is asked only
-- about `a.ipynb.R`; the diagnostics shown are the twin's (document_ext).
--
-- The buffer a notification is about: Neovim 0.12 passes its number to
-- Client:notify; 0.11 does not, so it is found from the document URI (a
-- loaded notebook buffer with that URI, never vim.uri_to_bufnr, which would
-- make a buffer).
--
-- Params Neovim hands to notify are shared between the clients of one sync
-- group, so they are copied, never changed.

local M = {}

local api = vim.api
local CV = require("jupynvim.lsp.codeview")
local Notebook = require("jupynvim.notebook")
local NBP = require("jupynvim.lsp.notebook")
local TR = require("jupynvim.lsp.translate")
local RM = require("jupynvim.lsp.rowmap")
local ED = require("jupynvim.lsp.edits")

-- a text-mode server's formatting is asked about a format document (lsp/textformat.lua, loaded when the first request
-- is made: it needs the plugin's save hooks)
local TF_MOD
local function TF()
  TF_MOD = TF_MOD or require("jupynvim.lsp.textformat")
  return TF_MOD
end

local SYNC_FULL, SYNC_INCREMENTAL = 1, 2
local PUBLISH = "textDocument/publishDiagnostics"

-- the clients jupynvim runs for itself: the cell-aware kernel completion
-- (reads the buffer itself; only its answers get the refresh step, see
-- install_own) and the remote relays (never on notebooks)
local function skipped(client)
  local name = client.name or ""
  return name == "jupynvim_kernel" or name:sub(1, 9) == "jupynvim:"
end

-- how Neovim syncs this client: the change kind of its group
local function sync_kind(client)
  local caps = client.server_capabilities or {}
  local sync = caps.textDocumentSync
  local change = type(sync) == "table" and sync.change or (type(sync) == "number" and sync or 0)
  if change == SYNC_INCREMENTAL and (client.flags or {}).allow_incremental_sync == false then
    change = SYNC_FULL
  end
  return change
end
M.sync_kind = sync_kind

-- Servers that advertise notebook support and are still sent the code view
-- as text. The audit of the real servers (tests/lib/lsp/probe_modes.py, run
-- on each server's notebook mode and its text mode over the same fixtures)
-- put a server here when its notebook mode fails a check its text mode
-- passes: pylsp (hover and completion per cell, pyflakes fails on the
-- magics of its concatenation) and basedpyright (its notebook mode reports
-- the IPython help row `np.arange?` as a syntax error, which the code view
-- blanks).
M.TEXT_MODE = { pylsp = true, basedpyright = true }

-- Servers whose pull for a notebook cell answers fewer items than their
-- push: with the pull announced to them they are sent the code view as text
-- (the pull is Neovim's, on a client somebody else started); a client
-- jupynvim started announces no pull and gets the notebook protocol.
M.NO_CELL_PULL = { basedpyright = true }

-- The mode of `client` for notebook buffer `buf`, decided when the client
-- first meets the buffer: "notebook" when the server's notebookDocumentSync
-- names the notebook and its cells' language, the server is not in
-- TEXT_MODE, and it is not one of NO_CELL_PULL that was told it may pull;
-- else "text".
function M.mode(client, buf)
  local caps = client.server_capabilities
  if not NBP.matches(caps and caps.notebookDocumentSync, buf) then return "text" end
  local name = client.name or ""
  if M.TEXT_MODE[name] then return "text" end
  local td = client.capabilities and client.capabilities.textDocument
  if M.NO_CELL_PULL[name] and td and td.diagnostic ~= nil then return "text" end
  return "notebook"
end

-- ── the diagnostics that exist only because of the code view ────────────────

-- pycodestyle's blank-line rules fire on the first row of a cell, where the
-- cells above are blank rows or other code with no blank lines between
local FIRST_ROW_STYLE = { E301 = true, E302 = true, E303 = true, E305 = true, E306 = true }

-- What an IPython kernel runs that a module does not have, which a server that
-- reads the code view as a module reports (VS Code's Python servers do not,
-- they read a notebook in IPython's mode):
--   * the names IPython puts in every kernel's namespace: its builtins
--     display, get_ipython and __IPYTHON__, and the history (In, Out, _ih,
--     _oh, _dh, _, __, ___, _i, _ii, _iii, _i<N>, _<N>). A report that such a
--     name is not defined (pyright's and basedpyright's reportUndefinedVariable,
--     pyflakes' "undefined name", F821) is dropped, and so is any other report
--     on that same name (basedpyright's "Argument type is unknown" of it); a
--     notebook that defines the name itself gets no such report;
--   * an await, async for, async with or async comprehension at a cell's top
--     level (IPython's autoawait runs the cell as a coroutine, as Python's
--     top-level await allows), reported as outside an async function (a report
--     with no code at the `await` or `async` keyword: pyright's and
--     basedpyright's, and pyflakes' "'yield' outside function"). One inside a
--     def, a lambda or a class body is no top-level one, and is kept.
local IPYTHON_NAMES = {
  display = true, get_ipython = true, __IPYTHON__ = true, In = true, Out = true, _ih = true, _oh = true, _dh = true,
  _ = true, __ = true, ___ = true, _i = true, _ii = true, _iii = true,
}

local function ipython_name(name)
  return name ~= nil and (IPYTHON_NAMES[name] or name:find("^_i?%d+$") ~= nil)
end

-- the server's report that a name is not defined
local function undefined_report(d)
  local code = d.code
  if code == "reportUndefinedVariable" or code == "F821" then return true end
  return d.source == "pyflakes" and type(d.message) == "string" and d.message:find("^undefined name") ~= nil
end

-- the byte of row `l` at `ch`, a character of the client's encoding `enc`
local function byte_at(l, ch, enc)
  if not l:find("[\128-\255]") then return ch end
  local ok, b = pcall(vim.str_byteindex, l, enc or "utf-16", ch, false)
  return ok and b or ch
end

local function indent_of(l) return #l:match("^[ \t]*") end

-- Is the keyword at row `row` of code cell `c` (of layout `lay`) at the cell's top level: no def, class or lambda
-- around it? `lead` is the row's text before it.
local function top_level(lay, c, row, lead)
  -- (a lambda before it, or a def or class on its own row: `def f(): return await g()`)
  if lead:find("%f[%w_]lambda%f[^%w_]") or lead:find("%f[%w_]def%f[^%w_]") or lead:find("%f[%w_]class%f[^%w_]") then
    return false
  end
  local rows = lay.rows
  local e = c.stop - 1
  if e > #rows - 1 then e = #rows - 1 end
  local cont = CV.continuation_rows(rows, c.start, e)
  -- the indentation of the statement the keyword is in (a row that continues one is the statement's)
  local r = row
  while r > c.start and cont[r] do r = r - 1 end
  local limit = indent_of(rows[r + 1])
  for k = r - 1, c.start, -1 do
    local t = rows[k + 1]
    if limit == 0 then break end
    if not cont[k] and t:find("^%s*[^%s#]") then
      local ind = indent_of(t)
      if ind < limit then
        if t:find("^%s*def%f[^%w_]") or t:find("^%s*async%s+def%f[^%w_]") or t:find("^%s*class%f[^%w_]") then
          return false
        end
        limit = ind
      end
    end
  end
  return true
end

-- the reports of `diags` (text-mode diagnostics of Python notebook layout `lay`, client encoding `enc`) that are about
-- what an IPython kernel has and a module lacks, as a set of the reports
local function ipython_reports(lay, diags, enc)
  local drop, names = {}, nil
  local rows = lay.rows
  for _, d in ipairs(diags) do
    local rng = d.range
    local s = rng and rng.start
    local l = s and type(s.line) == "number" and type(s.character) == "number" and rows[s.line + 1]
    if l then
      local b = byte_at(l, s.character, enc)
      local word = l:sub(b + 1):match("^[%a_][%w_]*")
      if undefined_report(d) and ipython_name(word) then
        drop[d] = true
        names = names or {}
        names[s.line .. ":" .. s.character .. ":" .. word] = true
      elseif d.code == nil and (word == "await" or word == "async") then
        local c = CV.cell_at(lay, s.line)
        if c and c.type == "code" and top_level(lay, c, s.line, l:sub(1, b)) then drop[d] = true end
      end
    end
  end
  if names then
    -- (another report on such a name: the same row, character and name)
    for _, d in ipairs(diags) do
      local s = d.range and d.range.start
      local l = not drop[d] and s and type(s.line) == "number" and type(s.character) == "number" and rows[s.line + 1]
      if l then
        local e = d.range["end"]
        local word = l:sub(byte_at(l, s.character, enc) + 1):match("^[%a_][%w_]*")
        if word and names[s.line .. ":" .. s.character .. ":" .. word] and e and e.line == s.line
            and byte_at(l, e.character, enc) - byte_at(l, s.character, enc) == #word then
          drop[d] = true
        end
      end
    end
  end
  return drop
end

-- `diags`: LSP diagnostics of notebook buffer `buf` in text mode, from a client
-- whose position encoding is `enc`. Returns the list without the ones the code
-- view made up (never the table passed).
function M.filter(buf, diags, enc)
  local lay = CV.layout(buf)
  if not lay or type(diags) ~= "table" then return diags end
  local is_code = lay.is_code
  local ipy = lay.lang == "python" and ipython_reports(lay, diags, enc) or nil
  local out, n = {}, 0
  for _, d in ipairs(diags) do
    local keep = true
    local rng = d.range
    local s = rng and rng.start and rng.start.line
    if type(s) == "number" then
      if not is_code[s] then
        keep = false
      elseif ipy and ipy[d] then
        keep = false
      elseif d.code == "reportUnusedExpression" then
        -- the value a cell displays, `df` on its last row
        local c = CV.cell_at(lay, s)
        if c and c.last_code and rng.start.character == 0 and rng["end"] and rng["end"].line == c.last_code then
          keep = false
        end
      elseif d.source == "pycodestyle" and d.code ~= nil then
        local code = tostring(d.code)
        if code == "W391" then
          keep = false
        elseif FIRST_ROW_STYLE[code] then
          local c = CV.cell_at(lay, s)
          if c and c.first_code == s then keep = false end
        end
      end
    end
    if keep then
      n = n + 1
      out[n] = d
    end
  end
  return out
end

-- ── the text sync ───────────────────────────────────────────────────────────

local function noop_change()
  return { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }, text = "" }
end

-- The one range change that turns `prev` (rows the server holds) into `curr`,
-- or the no-op change when they are the same, or nil when a range cannot say
-- it (a side with no row: the caller sends the whole text).
local function range_change(prev, curr, encoding)
  if prev == curr then return noop_change() end
  local np, nc = #prev, #curr
  if np == 0 or nc == 0 then return nil end
  local m = np < nc and np or nc
  local first = 0
  while first < m and prev[first + 1] == curr[first + 1] do first = first + 1 end
  if first == np and first == nc then return noop_change() end
  local suffix, room = 0, m - first
  while suffix < room and prev[np - suffix] == curr[nc - suffix] do suffix = suffix + 1 end
  return require("vim.lsp.sync").compute_diff(prev, curr, first, np - suffix, nc - suffix, encoding or "utf-16", "\n")
end
M._range_change = range_change

-- ── the document name a server is shown ─────────────────────────────────────

-- The extension a server needs on a document's file name before it reads
-- the document, or nil for a server that reads any name; and whether it also
-- needs the code view under the notebook's own name (a twin, below).
--   LanguageServer.jl (JuliaWorkspaces' is_path_julia_file): the `julials`
--   config of nvim-lspconfig, or any config that runs the package (`using
--   LanguageServer`) or Mason's `julia-lsp` wrapper.
--   The R languageserver package: its workspace index takes only `*.R`
--   files, so in a document of another name it resolves no name across
--   files (no definition in a sourced .R file, no use in the notebook from
--   that file, no rename of those uses). Its diagnostics (lintr) need the
--   document's file on disk: a name no file has fails them whole ("Failed to
--   run diagnostics"). So it gets a twin: the code view under the
--   notebook's own name too, whose file is there, synced message for
--   message with the `.R` one. Every request names the `.R` one; the
--   diagnostics shown are the twin's, and the `.R` one's are dropped. The
--   twin is in the index of some releases of the package, which then answer
--   with each place under both names (walk_back_once, below). The
--   `r_language_server` config of nvim-lspconfig, or any config that runs the
--   package (`languageserver::run()`, `library(languageserver)` under R or
--   Rscript) or a wrapper named `r-languageserver`.
local function is_r_exe(a)
  local base = a:match("[^/\\]+$") or a
  base = base:gsub("%.exe$", "")
  return base == "R" or base == "Rscript"
end

local function document_ext(client)
  if client.name == "julials" then return ".jl", false end
  if client.name == "r_language_server" then return ".R", true end
  local cmd = client.config and client.config.cmd
  if type(cmd) ~= "table" then return nil, false end
  local r_exe = type(cmd[1]) == "string" and is_r_exe(cmd[1])
  for _, a in ipairs(cmd) do
    if type(a) == "string" then
      if a:find("LanguageServer", 1, true) or a:find("julia%-lsp$") then return ".jl", false end
      if a:find("languageserver::", 1, true) or a:find("r%-languageserver$")
          or (r_exe and a:find("languageserver", 1, true)) then
        return ".R", true
      end
    end
  end
  return nil, false
end
M._document_ext = document_ext

-- `s` with every plain occurrence of `from` replaced by `to`.
local function replace_plain(s, from, to)
  local i = s:find(from, 1, true)
  if not i then return s end
  local out, n, pos = {}, 0, 1
  while i do
    out[n + 1] = s:sub(pos, i - 1)
    out[n + 2] = to
    n = n + 2
    pos = i + #from
    i = s:find(from, pos, true)
  end
  out[n + 1] = s:sub(pos)
  return table.concat(out)
end

-- What a server sends back unread (completion and code action `data`, a
-- command's `arguments`): only a whole URI in it is translated, both ways,
-- so it reaches the server again exactly as the server made it.
local OPAQUE = { data = true, arguments = true }

local function back_string(jnv, s, opaque)
  local exact = jnv.back[s]
  if exact then return exact end
  if opaque or #s < jnv.min_len then return s end
  for from, to in pairs(jnv.back_text) do
    if s:find(from, 1, true) then s = replace_plain(s, from, to) end
  end
  return s
end

-- Every name in `t` (a table decoded from the server, changed in place) of
-- a document the server was shown under another name gets the notebook's
-- own: a string value or a key equal to the server's URI, and the server's
-- URI or file path inside a longer string. A map keyed by both a `.R` name
-- and its twin (WorkspaceEdit.changes of the R languageserver) keeps the `.R`
-- key's value under the notebook's name: the map member of the rule of
-- walk_back_once below.
local function walk_back(jnv, t, opaque)
  local renames
  for k, v in pairs(t) do
    local tv = type(v)
    if tv == "string" then
      local nv = back_string(jnv, v, opaque)
      if nv ~= v then t[k] = nv end
    elseif tv == "table" then
      walk_back(jnv, v, opaque or OPAQUE[k] == true)
    end
    if type(k) == "string" and jnv.back[k] then
      renames = renames or {}
      renames[k] = jnv.back[k]
    end
  end
  if renames then
    for k, nk in pairs(renames) do
      t[nk] = t[k]
      t[k] = nil
    end
  end
end

-- `v` with every string or key equal to the URI of a notebook the server
-- knows under another name replaced by that name (a copy where anything
-- changed: params are shared, and never changed).
local function to_server(jnv, v)
  local tv = type(v)
  if tv == "string" then return jnv.fwd[v] or v end
  if tv ~= "table" then return v end
  local out
  for k, x in pairs(v) do
    local nx = to_server(jnv, x)
    local nk = type(k) == "string" and jnv.fwd[k] or k
    if nx ~= x or nk ~= k then
      if not out then
        out = {}
        for kk, vv in pairs(v) do out[kk] = vv end
        setmetatable(out, getmetatable(v))
      end
      if nk ~= k then out[k] = nil end
      out[nk] = nx
    end
  end
  return out or v
end
M._to_server, M._walk_back = to_server, walk_back

-- ── an answer that names a place under both of the notebook's names ─────────
--
-- A server shown the notebook twice (the R languageserver: the code view as
-- `a.ipynb.R` and a twin under `a.ipynb`, see document_ext) can hold both in
-- its index, and then names each place of the notebook under both names (the
-- 0.3.18 release does; 0.3.20 does not). walk_back gives both names back as
-- the notebook's, so Neovim would list a place twice and apply an edit twice
-- (a `documentChanges` edit applied twice corrupts the text). The rule, for
-- every answer and server message of such a client: an element of an array
-- that names a twin and not a `.R` name is dropped when the same array holds an
-- equal element, equal once the names are given back, that named the `.R` name.
-- An element that names only the twin stays (it is the notebook's own place,
-- as for a definition in the notebook asked from another file), and so does
-- one that names both. A map keyed by both names keeps the `.R` key's value
-- (walk_back). The two names are told apart before walk_back makes them one:
-- scan marks, walk_back translates, drop_doubles compares. It is exact for
-- any state of the server's index, never a guess at its version; the cost is
-- one more walk over an answer, and only for a client that has a twin.

local MARK_TWIN, MARK_R = 1, 2

-- Marks, in the arrays of `v` (not inside an opaque key), each element table
-- that holds a twin's name (MARK_TWIN) or a `.R` name (MARK_R, also when it
-- holds a twin's too) in a string at any depth, `data` included, and puts every
-- array that has both kinds in `arrays` as { array, marks }. Returns whether
-- `v` holds a twin's name and whether it holds a `.R` name.
local function scan(jnv, v, opaque, arrays)
  if type(v) == "string" then
    if jnv.twin_of[v] then return true, false end
    if jnv.twins[v] then return false, true end
    return false, false
  end
  local twin, r = false, false
  local marks, n_twin, n_r
  if not opaque and v[1] ~= nil then marks, n_twin, n_r = {}, 0, 0 end
  for k, x in pairs(v) do
    local tx = type(x)
    local tw, rr = false, false
    if tx == "string" then
      if jnv.twin_of[x] then tw = true elseif jnv.twins[x] then rr = true end
    elseif tx == "table" then
      tw, rr = scan(jnv, x, opaque or OPAQUE[k] == true, arrays)
    end
    if tw then twin = true end
    if rr then r = true end
    if marks and tx == "table" then
      if rr then
        marks[k] = MARK_R
        n_r = n_r + 1
      elseif tw then
        marks[k] = MARK_TWIN
        n_twin = n_twin + 1
      end
    end
  end
  if marks and n_twin > 0 and n_r > 0 then arrays[#arrays + 1] = { v, marks } end
  return twin, r
end

-- `v` as one string that two equal values (tables of strings, numbers,
-- booleans and nested tables, in any order of their keys) share and no two
-- different ones do: strings carry their length, a map lists its keys sorted.
local function canonical(v, out)
  local tv = type(v)
  if tv == "string" then
    out[#out + 1] = #v .. ":" .. v
  elseif tv == "table" then
    local n, nk = #v, 0
    for _ in pairs(v) do nk = nk + 1 end
    out[#out + 1] = "{"
    if n > 0 and n == nk then
      for i = 1, n do canonical(v[i], out) end
    else
      local keys, mixed = {}, false
      for k in pairs(v) do
        keys[#keys + 1] = k
        if type(k) ~= type(keys[1]) then mixed = true end
      end
      table.sort(keys, mixed and function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then return ta < tb end
        return a < b
      end or nil)
      for i = 1, nk do
        canonical(keys[i], out)
        out[#out + 1] = "="
        canonical(v[keys[i]], out)
      end
    end
    out[#out + 1] = "}"
  else
    out[#out + 1] = tostring(v) .. ";"
  end
  return out
end

-- Remove from `arr`, keeping the order of the rest, every element marked
-- MARK_TWIN that equals an element marked MARK_R.
local function drop_doubles(arr, marks)
  local len = #arr
  local seen, any = {}, false
  for i = 1, len do
    if marks[i] == MARK_R then
      seen[table.concat(canonical(arr[i], {}))] = true
      any = true
    end
  end
  if not any then return end
  local n = 0
  for i = 1, len do
    local e = arr[i]
    if not (marks[i] == MARK_TWIN and seen[table.concat(canonical(e, {}))]) then
      n = n + 1
      arr[n] = e
    end
  end
  for i = n + 1, len do arr[i] = nil end
end

-- walk_back, and then the rule above: what every answer and server message of
-- a client goes through. For a client with no twin it is walk_back.
local function walk_back_once(jnv, t)
  if next(jnv.twins) == nil then return walk_back(jnv, t) end
  local arrays = {}
  scan(jnv, t, false, arrays)
  walk_back(jnv, t)
  for i = 1, #arrays do drop_doubles(arrays[i][1], arrays[i][2]) end
end
M._walk_back_once = walk_back_once

-- The state of one (client, buffer): the mode, the document URI Neovim uses
-- (`uri`), the one the server is shown (`server_uri`, the same unless the
-- server reads documents by extension), whether the code view is also open
-- under `uri` (`twin`), and the code view rows it was last sent (`lines`,
-- nil: nothing sent yet).
function M._new_state(client, buf)
  local mode = M.mode(client, buf)
  local uri = vim.uri_from_bufnr(buf)
  local st = { mode = mode, uri = uri, server_uri = uri, buf = buf }
  if mode == "notebook" then
    st.nbsync = client.server_capabilities.notebookDocumentSync
    st.version, st.sent, st.by_uri, st.diag, st.pulls = 0, {}, {}, {}, {}
  else
    local ext, twin = document_ext(client)
    if ext then
      st.server_uri = uri .. ext
      st.twin = twin or nil
    end
  end
  return st
end

-- Keep `st` as the state of (client, `buf`), with its name map. The map is
-- kept for the client's life: a server can answer, publish or ask about a
-- document after it was closed, and its name must still come back as the
-- notebook's (never as a buffer of its own).
local function track(jnv, buf, st)
  jnv.bufs[buf] = st
  local s, u = st.server_uri, st.uri
  if st.twin then
    -- (kept for the client's life too: a late publish of the `.R` name is
    -- still dropped, a late message about the twin's name still held back)
    jnv.twins[s] = u
    jnv.twin_uris[u] = true
    jnv.twin_of[u] = s
  end
  if s ~= u and not jnv.back[s] then
    jnv.fwd[u] = s
    jnv.back[s] = u
    jnv.back_text[s] = u
    local sp, up = vim.uri_to_fname(s), vim.uri_to_fname(u)
    if sp ~= s and sp ~= "" then jnv.back_text[sp] = up end
    local n = #s
    if sp ~= "" and #sp < n then n = #sp end
    if jnv.min_len == math.huge or n < jnv.min_len then jnv.min_len = n end
    jnv.mapped = true
  end
  return st
end

-- What the server of text-mode state `st` holds from now on: `lay`, the layout
-- of the code view it was sent at `version`. st.held is the latest ({ lines,
-- lay, key }); st.ring the last RING of them, for the diagnostics and edits
-- the server computed on an earlier text (a message names a version).
local RING = 8
local function hold(st, lay, version)
  st.held = { lines = lay.rows, lay = lay, key = CV.code_key(lay) }
  local ring = st.ring
  if not ring then
    ring = {}
    st.ring = ring
  end
  ring[#ring + 1] = { version = type(version) == "number" and version or -1, lay = lay }
  if #ring > RING then table.remove(ring, 1) end
end

-- The text the server of `st` holds, as a text document.
local function held_text(st)
  local t = st.held.text
  if t == nil then
    local rows = st.held.lines
    t = #rows == 0 and "" or (table.concat(rows, "\n") .. "\n")
    st.held.text = t
  end
  return t
end

-- The layout of the text a server held at `version` of the text-mode state `st`: the latest change of code at or
-- before that version (only a change of code is sent), else the layout it holds now.
local function layout_at(st, version)
  if type(version) == "number" and st.ring then
    local best
    for _, e in ipairs(st.ring) do
      if e.version <= version and (not best or e.version >= best.version) then best = e end
    end
    if best then return best.lay end
  end
  return st.held.lay
end

-- the names a server may give the document of text-mode state `st` in an answer
local function uri_set(st)
  local set = { [st.uri] = true }
  if st.server_uri then set[st.server_uri] = true end
  return set
end

-- The didChange params that carry the code view of `buf` to a client whose
-- state is `st`, at the version of `params`; updates `st`. Only a change of
-- the code (CV.code_key) is sent: for any other (the plugin drew output,
-- separator or markdown rows) this returns nil and nothing goes to the
-- server, which keeps the text and the version of its last change of code (a
-- server that waits for its document to be quiet before it checks it would
-- never check it while a cell prints).
function M._change_params(client, buf, st, params)
  local lay = CV.layout(buf)
  local td = params.textDocument
  local held = st.held
  if held and held.key == CV.code_key(lay) then return nil end
  local change
  if sync_kind(client) == SYNC_INCREMENTAL and held then
    change = range_change(held.lines, lay.rows, client.offset_encoding)
  end
  if not change then change = { text = CV.text(buf) } end
  hold(st, lay, td.version)
  return {
    textDocument = { uri = st.server_uri or td.uri, version = td.version },
    contentChanges = { change },
  }
end

-- The loaded notebook buffer whose document `uri` is, or nil.
local function notebook_buf_of(uri)
  for b in pairs(Notebook.all()) do
    if api.nvim_buf_is_loaded(b) and vim.uri_from_bufnr(b) == uri then return b end
  end
  return nil
end

-- The given buffer number, when there is one; else the buffer from the URI.
local function given_buf(uri, bufnr)
  if bufnr and bufnr ~= 0 then
    if api.nvim_buf_is_valid(bufnr) and Notebook.get(bufnr) then return bufnr end
    return nil
  end
  return notebook_buf_of(uri)
end

local function state_of_uri(jnv, uri)
  for b, st in pairs(jnv.bufs) do
    if st.uri == uri then return b, st end
  end
  return nil
end

local function resolve_buf(jnv, uri, bufnr)
  if bufnr and bufnr ~= 0 then return given_buf(uri, bufnr) end
  local b = state_of_uri(jnv, uri)
  if b then return b end
  return notebook_buf_of(uri)
end

local function copy_params(params, textdoc_extra)
  local p = {}
  for k, v in pairs(params) do p[k] = v end
  local td = {}
  for k, v in pairs(params.textDocument) do td[k] = v end
  if textdoc_extra then for k, v in pairs(textdoc_extra) do td[k] = v end end
  p.textDocument = td
  return p
end

-- The handlers of the messages that carry a notebook's text, called with the
-- client, its bridge state, Neovim's params and buffer number. Each returns
-- the params to send in place of Neovim's, nil to send Neovim's, or false to
-- send nothing (it sent what the server needs itself, through jnv.send).
local NOTIFY = {}

-- A fault in the bridge must not break the client (Neovim's own flush runs in
-- a timer): it is logged once per message, and the message goes out as
-- Neovim made it.
local reported = {}
local function contain(where, err)
  local msg = where .. ": " .. tostring(err)
  if reported[msg] then return end
  reported[msg] = true
  pcall(function() require("jupynvim.log").error("lsp bridge: " .. msg) end)
  vim.schedule(function()
    vim.notify_once("jupynvim: the language server bridge failed (" .. msg .. "), see the plugin log", vim.log.levels.ERROR)
  end)
end

-- ── the plugin's drawing is no change of the code ───────────────────────────
--
-- Neovim reads every change of a buffer's rows as a change of its text: a request's answer is dropped when the
-- buffer's changedtick moved (ctx.version, vim.lsp.util.buf_versions) or its cursor row did, and a versioned
-- TextDocumentEdit is refused when the buffer is newer than the version it names. For a notebook every output
-- frame is such a change, though the code did not change. A request, a server's edit or an asynchronous
-- formatter whose code (CV.code_key) is the notebook's code now is therefore treated as on a file whose text
-- did not change: the handler gets the changedtick as ctx.version and ctx.params with their rows moved to where
-- they are now, a TextDocumentEdit carries the changedtick, and a formatter's result is rebased (CV.rebase). When the
-- code changed meanwhile nothing is refreshed: Neovim drops or refuses it, as on a file.

-- what a request about notebook buffer `b` was made on: the changedtick Neovim read, the layout (whose code key is
-- read when the answer comes) and a copy of Neovim's own params
local function request_record(b, params, st)
  local lay = CV.layout(b)
  if not lay then return nil end
  local td = params.textDocument
  return {
    tick = vim.lsp.util.buf_versions[b], lay = lay, params = vim.deepcopy(params),
    -- (the rows move only for a request about this notebook's document: an item sent back to a resolve request names
    -- rows of the layout it was made in, a request about another document names rows that are not this notebook's)
    own = type(td) == "table" and (st == nil or td.uri == st.uri),
  }
end
M._record = request_record

-- Give the handler context `ctx` of the answer to the request `rec` of buffer `b` the version and the rows of now,
-- when only the plugin's drawing changed the notebook since (the code key is the one of the request).
local function refresh_ctx(b, rec, ctx)
  local tick = vim.lsp.util.buf_versions[b]
  if tick == rec.tick or not api.nvim_buf_is_valid(b) then return end
  local lay = CV.layout(b)
  if not lay or CV.code_key(lay) ~= CV.code_key(rec.lay) then return end
  ctx.version = tick
  local f = rec.own and CV.map(rec.lay, lay) or CV.IDENTITY
  if f ~= CV.IDENTITY then
    local p = RM.params(rec.params, f)
    if p ~= nil then ctx.params = p end
  end
end
M._refresh = refresh_ctx

-- Neovim's completion (vim.lsp.completion: its trigger, its autotrigger and the LSP omnifunc) reads no ctx. Once
-- every client it asked has answered, it drops all the answers when the cursor is not on the row it was asked on, a
-- row it keeps in its own closure (`cursor_row` of the `callback` its request loop calls, in Neovim 0.11 and 0.12),
-- and the plugin's drawing above the cursor moves that row. So, right before that check, whichever client answered
-- last, the row it keeps is moved to where the asked row is now, as ctx.params are, when only the plugin's drawing
-- changed the notebook since the ask and the cursor is on that row's place. A user who typed or moved the cursor
-- meets Neovim's own rule.
local COMPLETION_SRC = "vim/lsp/completion.lua"
-- the checks put in place of Neovim's callback (one per completion round: its clients' handlers share it)
local pinned = setmetatable({}, { __mode = "k" })

-- the index and the value of upvalue `name` of function `f`
local function upvalue_of(f, name)
  for i = 1, 255 do
    local n, v = debug.getupvalue(f, i)
    if n == nil then return nil end
    if n == name then return i, v end
  end
  return nil
end

-- Move the row that Neovim's completion callback `keep` keeps (its upvalue `ri`) for the request `rec` of buffer
-- `b`, asked in window `win`, to where that row is now.
local function pin_row(b, rec, keep, ri, win)
  local _, row = debug.getupvalue(keep, ri)
  local pos = rec.params.position
  if type(row) ~= "number" or type(pos) ~= "table" or type(pos.line) ~= "number" or row ~= pos.line + 1 then return end
  if vim.lsp.util.buf_versions[b] == rec.tick or not api.nvim_buf_is_valid(b) then return end
  local lay = CV.layout(b)
  if not lay or CV.code_key(lay) ~= CV.code_key(rec.lay) then return end
  local r = CV.map(rec.lay, lay)(pos.line)
  if type(r) ~= "number" or r == pos.line then return end
  if not (type(win) == "number" and api.nvim_win_is_valid(win)) then win = api.nvim_get_current_win() end
  if api.nvim_win_get_buf(win) ~= b or api.nvim_win_get_cursor(win)[1] ~= r + 1 then return end
  debug.setupvalue(keep, ri, r + 1)
end

-- When `handler` is the one Neovim's completion gave a client for request `rec` of buffer `b`, put the check of
-- pin_row in front of the callback its clients' handlers share (once per round). Another completion's handler (a
-- completion plugin's) is left alone.
local function pin_completion(b, rec, handler)
  if type(handler) ~= "function" then return end
  local info = debug.getinfo(handler, "S")
  local src = info and info.source
  if type(src) ~= "string" or src:sub(-#COMPLETION_SRC) ~= COMPLETION_SRC then return end
  local ci, keep = upvalue_of(handler, "callback")
  if not ci or type(keep) ~= "function" or pinned[keep] then return end
  local ri, row = upvalue_of(keep, "cursor_row")
  if not ri or type(row) ~= "number" then return end
  local _, win = upvalue_of(keep, "win")
  local function check(...)
    local ok, e = pcall(pin_row, b, rec, keep, ri, win)
    if not ok then contain("completion", e) end
    return keep(...)
  end
  pinned[check] = true
  debug.setupvalue(handler, ci, check)
end

-- A request Neovim sends to every client and judges once all have answered (vim.lsp.buf_request_all: hover,
-- signatureHelp, the locations, references, code actions, code lenses, folding ranges) keeps each answer until the
-- last one is in, and the plugin's drawing can move the rows meanwhile: a kernel that runs a cell keeps the kernel
-- client's answer waiting while its outputs are drawn. So each answer of such a round is noted with the layout its rows
-- are in when it is kept (the layout of the moment it reached Neovim's handler, after the bridge moved its rows), and
-- right before Neovim reads them all, each one kept in an earlier layout has its rows moved to the layout now, when
-- only the plugin's drawing changed the notebook since (the code key is the same). When the code changed they stay as
-- they are, and Neovim's own checks stand.
local ROUND_SRC = "vim/lsp.lua"
-- the shared handlers of the rounds whose callback is wrapped; the layout each kept answer's rows are in
local rounds = setmetatable({}, { __mode = "k" })
-- the version a text-mode server gave a TextDocumentEdit whose version the bridge made the changedtick (the answer's
-- version step, the round move): what the server gets back when Neovim sends the action that holds it to
-- codeAction/resolve
local server_version = setmetatable({}, { __mode = "k" })
local function set_version(ch, v)
  if server_version[ch] == nil then server_version[ch] = ch.textDocument.version end
  ch.textDocument.version = v
end
local kept_in = setmetatable({}, { __mode = "k" })

-- Apply `fn(list, ch)` to every list of TextEdits of the WorkspaceEdit `edit` that is about a document of `uris`:
-- each `changes[uri]` list (`ch` nil) and each TextDocumentEdit's `edits` (`ch` the TextDocumentEdit).
local function each_workspace_lists(edit, uris, fn)
  if type(edit) ~= "table" then return end
  if type(edit.changes) == "table" then
    for uri, list in pairs(edit.changes) do
      if uris[uri] and type(list) == "table" then fn(list, nil) end
    end
  end
  if type(edit.documentChanges) == "table" then
    for _, ch in ipairs(edit.documentChanges) do
      local td = type(ch) == "table" and ch.textDocument
      if type(td) == "table" and uris[td.uri] and type(ch.edits) == "table" then fn(ch.edits, ch) end
    end
  end
end

-- The same for every WorkspaceEdit an answer holds: the answer itself (a rename), a code action's `edit` (a resolve,
-- an executeCommand answer), and the `edit` of each action of a list.
local function each_edit_lists(result, uris, fn)
  if type(result) ~= "table" then return end
  each_workspace_lists(result, uris, fn)
  each_workspace_lists(result.edit, uris, fn)
  if result[1] ~= nil then
    for _, a in ipairs(result) do
      if type(a) == "table" then each_workspace_lists(a.edit, uris, fn) end
    end
  end
end

-- Move the rows of the answers `results` of a round about notebook buffer `b` (request `method`) to the layout now.
local function remap_round(b, results, method)
  if type(results) ~= "table" or not api.nvim_buf_is_valid(b) then return end
  local now, key, uri
  for client_id, resp in pairs(results) do
    local r = type(resp) == "table" and resp.result
    local lay = type(r) == "table" and kept_in[r]
    if lay then
      kept_in[r] = nil
      now = now or CV.layout(b)
      if now and lay ~= now then
        key = key or CV.code_key(now)
        if CV.code_key(lay) == key then
          local f = CV.map(lay, now)
          if f ~= CV.IDENTITY then
            uri = uri or vim.uri_from_bufnr(b)
            local uris = { [uri] = true }
            -- an edit that replaces several rows (a whole-document edit) is moved by what it changes, as the rows the
            -- plugin drew since are rows the server never saw (F25)
            local client = type(client_id) == "number" and vim.lsp.get_client_by_id(client_id)
            local enc = client and client.offset_encoding or "utf-16"
            each_edit_lists(r, uris, function(list) ED.by_hunks(list, lay, enc) end)
            resp.result = RM.result(r, f, uri, uris, method)
            -- the edits of the answer are on the rows of the layout now: stamped as of now, so that applying them moves
            -- them from here (and a version they carry is the changedtick now), never again from the layout they were
            -- stamped in
            if resp.result ~= nil then
              local tick = vim.lsp.util.buf_versions[b]
              each_edit_lists(resp.result, uris, function(list, ch)
                if ED.restamp_now(ch or list) and ch and type(ch.textDocument.version) == "number" then
                  set_version(ch, tick)
                end
              end)
              -- (a code action of the round, sent back to codeAction/resolve when it is picked, is on these rows too)
              if resp.result[1] ~= nil then
                for _, a in ipairs(resp.result) do ED.restamp_now(a) end
              end
            end
          end
        end
      end
    end
  end
end

-- When `handler` is the one vim.lsp.buf_request_all gave every client of a round about notebook buffer `b`, put
-- remap_round in front of the callback it calls once the last answer is in (once per round). Returns whether it is.
local function pin_round(b, handler, method)
  if type(handler) ~= "function" then return false end
  if rounds[handler] then return true end
  local info = debug.getinfo(handler, "S")
  local src = info and info.source
  if type(src) ~= "string" or src:sub(-#ROUND_SRC) ~= ROUND_SRC then return false end
  local ri, results = upvalue_of(handler, "results")
  local hi, callback = upvalue_of(handler, "handler")
  if not ri or type(results) ~= "table" or not hi or type(callback) ~= "function" then return false end
  rounds[handler] = true
  debug.setupvalue(handler, hi, function(res, ...)
    local ok, e = pcall(remap_round, b, res, method)
    if not ok then contain(method, e) end
    return callback(res, ...)
  end)
  return true
end

-- the handler of a request about notebook buffer `b`, in front of Neovim's own: the last step of an answer (`round`:
-- the answer is kept for a round, pin_round)
local function refresh_handler(b, rec, inner, round)
  return function(err, result, ctx, ...)
    if type(ctx) == "table" then
      local ok, e = pcall(refresh_ctx, b, rec, ctx)
      if not ok then contain("answer", e) end
    end
    if round and type(result) == "table" then kept_in[result] = CV.layout(b) end
    return inner(err, result, ctx, ...)
  end
end

-- The handler to send with request `method` (`params`, the `handler` Neovim gave) of `client` about notebook buffer
-- `b` (bridge state `st`; nil for the plugin's own kernel client, which is asked about the buffer's own document):
-- the refresh step in front of the handler Neovim calls.
local function fresh_handler(client, method, params, handler, b, st)
  local inner = handler or client.handlers[method] or vim.lsp.handlers[method]
  if not inner then return handler end
  local okr, rec = pcall(request_record, b, params, st)
  if not okr then
    contain(method, rec)
    return handler
  end
  if not rec then return handler end
  if method == "textDocument/completion" then
    local ok, e = pcall(pin_completion, b, rec, handler)
    if not ok then contain("completion", e) end
  end
  local okp, round = pcall(pin_round, b, handler, method)
  if not okp then
    contain(method, round)
    round = false
  end
  return refresh_handler(b, rec, inner, round)
end

-- jupynvim's own kernel client (lsp/kernel.lua: hover and completion from the notebook's kernel) is never bridged:
-- it is asked about the buffer's own rows. Neovim judges a hover by the context of the client that answered last,
-- and a kernel that is running a cell answers last (its inspect and complete wait for it), so its answers get the
-- refresh step of a bridged client's.
local function install_own(client)
  if client._jnv_own then return end
  client._jnv_own = true
  local request = client.request
  client.request = function(self, method, params, handler, bufnr)
    if type(params) == "table" and type(method) == "string" and method:sub(1, 13) == "textDocument/" then
      local b = bufnr
      if b == nil or b == 0 then b = api.nvim_get_current_buf() end
      if Notebook.get(b) then handler = fresh_handler(self, method, params, handler, b, nil) end
    end
    return request(self, method, params, handler, bufnr)
  end
end

-- A float Neovim opens from a buffer (vim.lsp.util.open_floating_preview: a hover, a signature, a diagnostic) is
-- closed when the cursor moves (CursorMoved, CursorMovedI by default), and an output frame drawn above the cursor
-- moves the cursor's row with its text. So a float opened from a notebook buffer gets, in place of those two close
-- events, a check of what moved the cursor: when the cursor is where the plugin's drawing took it (its row at the last
-- check moved by CV.map(that layout, the layout now), the same column, the same window) and the code is the same
-- (CV.code_key), the float stays and moves with the cursor's screen row, so it stays beside the text it is about;
-- otherwise Neovim's own close runs. Every other close event (typing, leaving the buffer, one the caller chose) is
-- Neovim's, unchanged.
local floats_wrapped = false
local CLOSE_ON_MOVE = { CursorMoved = true, CursorMovedI = true }
-- the floats that have the check
local held_floats = {}

-- Whether the cursor of window `win` (the float's own, `hold`: its layout, cursor and screen row at the last check)
-- is where only the plugin's drawing took it; then the float `fwin` is moved with the cursor's screen row.
local function drawn_only(b, win, fwin, hold)
  if api.nvim_get_current_win() ~= win or not api.nvim_buf_is_valid(b) or not api.nvim_win_is_valid(fwin) then
    return false
  end
  local lay = CV.layout(b)
  if not lay or CV.code_key(lay) ~= hold.key then return false end
  local cur = api.nvim_win_get_cursor(win)
  if cur[2] ~= hold.cur[2] or CV.map(hold.lay, lay)(hold.cur[1] - 1) ~= cur[1] - 1 then return false end
  local line = vim.fn.winline()
  if line ~= hold.line then
    local cfg = api.nvim_win_get_config(fwin)
    if cfg.relative == "win" and type(cfg.row) == "number" and type(cfg.col) == "number" then
      api.nvim_win_set_config(fwin, { relative = "win", win = cfg.win, row = cfg.row + (line - hold.line), col = cfg.col })
    end
  end
  hold.lay, hold.cur, hold.line = lay, cur, line
  return true
end

-- Give the float `fwin` that was opened from notebook buffer `b` in window `win` the check in place of its
-- cursor-move close events (once per float).
local function hold_float(b, win, fwin)
  if type(fwin) ~= "number" or fwin == win or held_floats[fwin] or not api.nvim_win_is_valid(fwin) then return end
  if api.nvim_win_get_config(fwin).relative == "" then return end
  local group = "nvim.preview_window_" .. fwin
  local ok, acs = pcall(api.nvim_get_autocmds, { group = group, buffer = b })
  if not ok or type(acs) ~= "table" then return end
  -- Neovim's close: one autocmd (one id) for every close event it was given, with the callback that closes the float
  local close = {}
  for _, a in ipairs(acs) do
    if CLOSE_ON_MOVE[a.event] and type(a.callback) == "function" then close[a.id] = a.callback end
  end
  if next(close) == nil then return end
  local lay = CV.layout(b)
  if not lay then return end
  local hold = { lay = lay, key = CV.code_key(lay), cur = api.nvim_win_get_cursor(win), line = vim.fn.winline() }
  held_floats[fwin] = true
  for id, cb in pairs(close) do
    local moved, other = {}, {}
    for _, a in ipairs(acs) do
      if a.id == id then
        local list = CLOSE_ON_MOVE[a.event] and moved or other
        list[#list + 1] = a.event
      end
    end
    api.nvim_del_autocmd(id)
    if #other > 0 then api.nvim_create_autocmd(other, { group = group, buffer = b, callback = cb }) end
    api.nvim_create_autocmd(moved, {
      group = group, buffer = b,
      callback = function(...)
        local okd, stay = pcall(drawn_only, b, win, fwin, hold)
        if not okd then contain("float", stay) end
        if okd and stay then return end
        held_floats[fwin] = nil
        return cb(...)
      end,
    })
  end
end

-- vim.lsp.util.open_floating_preview, which every caller looks up through the module table when it opens a float,
-- gives a float opened from a notebook buffer the check (hold_float); any other buffer's float is Neovim's alone.
-- Wrapped once per session.
local function keep_floats()
  if floats_wrapped then return end
  local util = vim.lsp and vim.lsp.util
  if not (util and type(util.open_floating_preview) == "function") then return end
  floats_wrapped = true
  local orig = util.open_floating_preview
  util.open_floating_preview = function(...)
    local b, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    if not Notebook.get(b) then return orig(...) end
    local res = vim.F.pack_len(orig(...))
    local ok, e = pcall(hold_float, b, win, res[2])
    if not ok then contain("float", e) end
    return vim.F.unpack_len(res)
  end
  api.nvim_create_autocmd("WinClosed", {
    group = api.nvim_create_augroup("jupynvim.lsp.floats", { clear = true }),
    callback = function(args)
      local w = tonumber(args.match)
      if w then held_floats[w] = nil end
    end,
  })
end

-- The TextDocumentEdits among `list` (a WorkspaceEdit's documentChanges) that name the document `uris` of the
-- text-mode notebook of `b` and carry a version of code that is the code of the notebook now get the changedtick.
-- One of version 0 (the version of the open, which a server keeps until the code first changes, as the plugin's
-- drawing is sent nothing) whose code is not the code now gets the changedtick before this one: Neovim checks no
-- edit of version 0, and refuses this one as it refuses an edit of a file that changed.
local function fresh_edit_versions(list, st, b)
  local tick = vim.lsp.util.buf_versions[b]
  local uris, key
  for _, ch in ipairs(list) do
    local td = type(ch) == "table" and ch.textDocument
    if type(td) == "table" and type(td.version) == "number" and td.version ~= tick then
      uris = uris or uri_set(st)
      if uris[td.uri] then
        if key == nil then
          local now = CV.layout(b)
          key = now and CV.code_key(now) or false
        end
        local lay = key and layout_at(st, td.version)
        if lay and CV.code_key(lay) == key then
          set_version(ch, tick)
        elseif td.version == 0 and type(tick) == "number" and tick > 1 then
          set_version(ch, tick - 1)
        end
      end
    end
  end
end

-- the answers that can hold a WorkspaceEdit
local EDIT_ANSWERS = {
  ["textDocument/rename"] = true, ["textDocument/codeAction"] = true, ["codeAction/resolve"] = true,
  ["workspace/executeCommand"] = true,
}

-- Apply `fn(documentChanges)` to every list of TextDocumentEdits an answer holds: a WorkspaceEdit's, a CodeAction's
-- edit's, those of a list of actions.
local function for_edit_lists(result, fn)
  if type(result) ~= "table" then return end
  if type(result.documentChanges) == "table" then fn(result.documentChanges) end
  if type(result.edit) == "table" and type(result.edit.documentChanges) == "table" then fn(result.edit.documentChanges) end
  if result[1] ~= nil then
    for _, a in ipairs(result) do
      if type(a) == "table" and type(a.edit) == "table" and type(a.edit.documentChanges) == "table" then
        fn(a.edit.documentChanges)
      end
    end
  end
end

-- the answers whose items carry additionalTextEdits Neovim applies when the item is accepted
local COMPLETION_ANSWERS = { ["textDocument/completion"] = true, ["completionItem/resolve"] = true }

-- Stamp (ED.stamp) the edits of the answer `result` of `method` about text-mode notebook `st` of buffer `b`, whose rows
-- were just put on the buffer: each TextDocumentEdit that is valid for the code of the notebook now (its version is the
-- changedtick, or none: an edit computed on code that is not the code now keeps the older version and Neovim refuses
-- it), each `changes` list, the additionalTextEdits of each completion item and, when `st` is the notebook the request
-- was about (`own`), each code action of the answer; the layout of a completion answer's items is kept (st.comp_lay).
local function stamp_answer(result, method, st, b, enc, own)
  if type(result) ~= "table" then return end
  if EDIT_ANSWERS[method] then
    local tick = vim.lsp.util.buf_versions[b]
    each_edit_lists(result, uri_set(st), function(list, ch)
      if ch == nil then
        ED.stamp(list, b, enc)
      else
        local v = ch.textDocument.version
        if type(v) ~= "number" or v == tick then ED.stamp(ch, b, enc) end
      end
    end)
    -- (Neovim sends the code action picked back to codeAction/resolve, and its rows, its edit's and its diagnostics',
    -- are read on this layout then)
    if not own then
      return
    elseif method == "textDocument/codeAction" then
      for _, a in ipairs(result) do
        if type(a) == "table" then ED.stamp(a, b, enc) end
      end
    elseif method == "codeAction/resolve" then
      ED.stamp(result, b, enc)
    end
  elseif COMPLETION_ANSWERS[method] then
    -- (the items of the latest completion answer are on these rows: one that Neovim or a completion plugin sends back to
    -- completionItem/resolve, maybe while a cell prints, is read on them)
    if own and method == "textDocument/completion" then st.comp_lay = CV.layout(b) end
    local lists = {}
    local items = method == "completionItem/resolve" and { result } or result.items or result
    for _, it in ipairs(items) do
      if type(it) == "table" and type(it.additionalTextEdits) == "table" then lists[#lists + 1] = it.additionalTextEdits end
    end
    if lists[1] ~= nil then ED.stamp_copies(lists, b, enc) end
  end
end

-- notebook mode: the states of the server the bridge has seen (the last RING). Each is the cells the server held
-- (st.by_uri, a new table for every change the bridge sent) with the layout and the changedtick at the latest
-- moment the bridge saw the server in step with the buffer (its code key is read when an edit asks for it).
local function nb_note(b, st)
  local lay = CV.layout(b)
  if not lay then return end
  local ring = st.vring
  if not ring then
    ring = {}
    st.vring = ring
  end
  local tick = vim.lsp.util.buf_versions[b]
  local last = ring[#ring]
  if last and last.by == st.by_uri then
    last.lay, last.tick = lay, tick
    return
  end
  ring[#ring + 1] = { by = st.by_uri, lay = lay, tick = tick }
  if #ring > RING then table.remove(ring, 1) end
end

-- The version a TextDocumentEdit of cell document `uri` that the server computed on the cell at `version` gets on
-- the notebook's buffer (lsp/translate.lua, edit_to_buffer): the changedtick when the code is as it was in the
-- latest state the bridge saw with the cell at that version, else the changedtick of that state, which Neovim
-- refuses as it refuses an edit of a file that changed.
local function nb_edit_version(st, uri, version)
  local b = st.buf
  local tick = vim.lsp.util.buf_versions[b]
  local ring = st.vring
  if type(version) ~= "number" or not ring then return tick end
  local lay = CV.layout(b)
  if not lay then return tick end
  local key = CV.code_key(lay)
  for i = #ring, 1, -1 do
    local e = ring[i]
    local cell = e.by[uri]
    if cell and cell.version == version then
      if CV.code_key(e.lay) == key then return tick end
      return math.max(1, e.tick)
    end
  end
  return math.max(1, tick - 1)
end
M._edit_version = nb_edit_version


-- Does Neovim open and close documents for this client (textDocumentSync
-- openClose)? A server it does not, never got the buffer's rows to close.
local function open_close(client)
  local sync = (client.server_capabilities or {}).textDocumentSync
  return (type(sync) == "number" and sync > 0) or (type(sync) == "table" and sync.openClose == true)
end

-- The notebook-protocol message that took the place of a textDocument one
-- Neovim made: Neovim re-pulls diagnostics and re-requests (semantic tokens,
-- inlay hints) when it hears LspNotify for its didOpen and didChange, which
-- is only fired for a message that is sent.
local function fire_notify(client, buf, method, params)
  vim.schedule(function()
    if client:is_stopped() or not api.nvim_buf_is_valid(buf) then return end
    local attached = client.attached_buffers
    if attached and not attached[buf] then return end
    pcall(api.nvim_exec_autocmds, "LspNotify", {
      buffer = buf, modeline = false,
      data = { client_id = client.id, method = method, params = params },
    })
  end)
end

-- Neovim sends the changes of a buffer a moment after they are made, and sends
-- them first when it sends a request. The layout the server holds when the
-- request is on the wire is the one after that, so it is sent here, before the
-- rows are read.
local function flush_changes(client, buf)
  local ok, CT = pcall(require, "vim.lsp._changetracking")
  if ok and type(CT) == "table" and type(CT.flush) == "function" then pcall(CT.flush, client, buf) end
end

-- ── a text-mode notebook while the plugin draws ─────────────────────────────
--
-- A text-mode server is sent nothing for the plugin's drawing (M._change_params), so what it published stays on
-- the rows of the text it computed it on, and Neovim keeps a list on the rows it was handed: a run's outputs drawn
-- above a diagnostic leave it on what is an output row now (vim.diagnostic.get, `]d` on Neovim 0.11, a quickfix list
-- made from it, the list shown again after a toggle). The bridge keeps the server's last list of each notebook
-- (st.pub, as the server sent it, the names given back) and hands Neovim that list again on the rows now whenever a
-- change of the buffer moved the rows of a diagnostic in it (relay_diagnostics, scheduled after each change while the
-- list holds a diagnostic, so it follows every frame of a cell that prints), as notebook mode's NBP.remap does. Neovim's own change tracking waits for a quiet moment before
-- its first send of a buffer's changes, and every output frame starts that wait again, so a code edit made while a
-- cell prints would not reach the server for as long as it prints: each text-mode notebook is also looked at, at most
-- every WATCH_MS while its buffer changes (the first change after a look starts the wait, later ones do not prolong
-- it), and when its code moved Neovim's tracking is flushed (the code view goes out through NOTIFY).

-- `result` (a publish of the server of text-mode state `st` of buffer `b`, the names given back) on the rows of the
-- layout now, from the layout of the text it was computed on (its version's, else the one the server holds), without
-- the diagnostics the code view made up (M.filter): a new table, `result` itself is never changed; nil when it has no
-- place. st.pub_sig becomes the signature of the layout it is placed on.
local function placed_publish(b, st, result, enc)
  local out = result
  local now = st.held and CV.layout(b)
  if now then
    local f = CV.map(layout_at(st, result.version), now)
    if f ~= CV.IDENTITY then
      out = RM.result(vim.deepcopy(result), f, nil, uri_set(st), PUBLISH, nil)
      if out == nil then return nil end
    end
    st.pub_sig = now.sig
  end
  local ok, kept = pcall(M.filter, b, out.diagnostics, enc)
  if not ok then
    contain(PUBLISH, kept)
    return out
  end
  return vim.tbl_extend("force", {}, out, { diagnostics = kept })
end

-- Hand Neovim the last list the server of text-mode state `st` published for buffer `b` again, on the rows now, when
-- the rows moved since it was placed. A list the server computed on an earlier code is placed from the layout of that
-- code too: a server publishes again after a change of code only when its diagnostics changed (pyright), so the list
-- of before is the server's list of now, and its rows are the rows of that code, cell by cell.
-- the rows a placed list puts its diagnostics on, as one string
local function rows_sig(diags)
  local parts = {}
  for i, d in ipairs(diags) do
    local r = d.range
    parts[i] = r and r.start and r["end"] and (r.start.line .. ":" .. r.start.character .. "-" .. r["end"].line .. ":"
      .. r["end"].character) or "?"
  end
  return table.concat(parts, ",")
end

local function relay_diagnostics(client, jnv, b, st)
  local pub = st.pub
  if not (pub and st.held and jnv.deliver and api.nvim_buf_is_loaded(b)) then return end
  local now = CV.layout(b)
  if not now or now.sig == st.pub_sig then return end
  local out = placed_publish(b, st, pub, client.offset_encoding)
  if not out then return end
  -- (handed on only when a diagnostic is on another row now: output rows drawn below every one of them change none)
  local sig = rows_sig(out.diagnostics)
  if sig == st.pub_rows then return end
  st.pub_rows = sig
  jnv.deliver(client, out.uri, out.diagnostics)
end
M._relay_diagnostics = relay_diagnostics

local WATCH_MS = 150

-- One look at state `st` of buffer `b` (see above). A notebook-mode state is sent the cells that changed by Neovim's
-- own change (NOTIFY, sync_notebook), which the flush sends when there is one, and nothing when the cells did not
-- change.
local function look_state(client, jnv, b, st)
  if st.mode == "notebook" then
    flush_changes(client, b)
    return
  end
  if not st.held then return end
  local now = CV.layout(b)
  if not now then return end
  if CV.code_key(now) ~= st.held.key then
    flush_changes(client, b)
  else
    relay_diagnostics(client, jnv, b, st)
  end
end

-- Has the server of state `st` diagnostics to keep on the rows now (text mode: its last list holds one; notebook mode:
-- a cell has one)?
local function has_diagnostics(st)
  if st.mode == "notebook" then return NBP.has_diagnostics(st) end
  return st.pub ~= nil and st.pub.diagnostics[1] ~= nil
end

-- Its diagnostics on the rows now (text mode: relay_diagnostics; notebook mode: NBP.remap).
local function replace_diagnostics(client, jnv, b, st)
  if st.mode == "notebook" then return NBP.remap(client, jnv, b, st) end
  return relay_diagnostics(client, jnv, b, st)
end

-- Look at state `st` of buffer `buf`, of either mode, while the buffer changes, for as long as it is the state of
-- (client, buf) (once per state; again after an unload took the buffer's change feed).
local function watch_state(client, jnv, buf, st)
  if st.watched then return end
  st.watched = true
  local pending, relaying = false, false
  local function live() return jnv.bufs[buf] == st and not st.closed and not client:is_stopped() end
  local ok = pcall(api.nvim_buf_attach, buf, false, {
    on_lines = function()
      if not live() then
        st.watched = nil
        return true
      end
      -- (a list with a diagnostic in it follows every frame: placed again once the change that moved its rows is
      -- done, in the same turn of the main loop, before anything reads it)
      if not relaying and has_diagnostics(st) then
        relaying = true
        vim.schedule(function()
          relaying = false
          if not live() or not api.nvim_buf_is_valid(buf) then return end
          local ok2, err = pcall(replace_diagnostics, client, jnv, buf, st)
          if not ok2 then contain("text watch", err) end
        end)
      end
      if pending then return end
      pending = true
      vim.defer_fn(function()
        pending = false
        if not live() or not api.nvim_buf_is_valid(buf) then return end
        local ok2, err = pcall(look_state, client, jnv, buf, st)
        if not ok2 then contain("text watch", err) end
      end, WATCH_MS)
    end,
    on_detach = function() st.watched = nil end,
  })
  if not ok then st.watched = nil end
end

-- Neovim sends a client the changes of a buffer only when its
-- textDocumentSync names a change kind. A notebook server may name none (it
-- holds the notebook through notebookDocumentSync alone): its changes are
-- then driven from the buffer's own events, debounced as Neovim's are.
local DRIVE_DEBOUNCE_MS = 150
-- Bring the cells of notebook-mode state `st` in step with the buffer (nothing is sent when the code cells did not
-- change) and note the state (nb_note).
local function sync_notebook(client, jnv, buf, st)
  NBP.sync(client, jnv, buf, st)
  NBP.remap(client, jnv, buf, st)
  nb_note(buf, st)
end

local function drive(client, jnv, buf, st)
  if st.driven or sync_kind(client) ~= 0 then return end
  st.driven = true
  local pending = false
  local function live() return jnv.bufs[buf] == st and not st.closed and not client:is_stopped() end
  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if jnv.bufs[buf] ~= st or client:is_stopped() then return true end
      if st.closed or pending then return end
      pending = true
      vim.defer_fn(function()
        pending = false
        if not live() or not api.nvim_buf_is_valid(buf) then return end
        local ok, err = pcall(sync_notebook, client, jnv, buf, st)
        if not ok then contain("notebook sync", err) end
      end, DRIVE_DEBOUNCE_MS)
    end,
  })
end

-- Open the notebook of `buf` on `client`, and keep it in step.
local function open_notebook(client, jnv, buf, st)
  NBP.open(client, jnv, buf, st)
  nb_note(buf, st)
  drive(client, jnv, buf, st)
  watch_state(client, jnv, buf, st)
end

-- Open the notebook of `buf` on a notebook-mode client that holds the
-- buffer's own rows as a text document (one the bridge met after Neovim
-- opened the buffer): the text document is closed, the notebook opened.
local function open_foreign(client, jnv, buf, st)
  if open_close(client) then
    jnv.send(client, "textDocument/didClose", { textDocument = { uri = st.uri } })
  end
  open_notebook(client, jnv, buf, st)
end

-- Close the notebook of a detached state on the server. Neovim's own didClose
-- of the detach was dropped (the state was kept open for a read), so its
-- effect, the end of the state, is done here.
local function close_detached(client, jnv, buf, st, where)
  local ok, err = pcall(NBP.close, client, jnv, buf, st)
  if not ok then contain(where, err) end
  if st.close_dropped and jnv.bufs[buf] == st then jnv.bufs[buf] = nil end
end

-- A client put back on a notebook it still holds open (see the LspDetach
-- autocommand at the end: a read that did not end in a new notebook): nothing
-- the server has is sent again, its cells are brought in step with the buffer,
-- and the buffer's change feed is attached again (an unload dropped it).
local function resume(client, jnv, buf, st)
  st.detached = nil
  st.driven = nil
  drive(client, jnv, buf, st)
  watch_state(client, jnv, buf, st)
  local ok, err = pcall(sync_notebook, client, jnv, buf, st)
  if not ok then contain("resume", err) end
end

-- The open of `buf`'s code view on a server that holds the buffer's own rows
-- under the buffer's URI (a client the bridge met only after Neovim opened
-- the document): the server is told the buffer's document is closed and the
-- code view is open under the name it reads.
local function reopen_as_server_doc(client, jnv, buf, st, version)
  if not open_close(client) then return end
  jnv.send(client, "textDocument/didClose", { textDocument = { uri = st.uri } })
  hold(st, CV.layout(buf), version)
  watch_state(client, jnv, buf, st)
  local td = {
    uri = st.server_uri,
    version = version,
    languageId = client.get_language_id and client.get_language_id(buf, vim.bo[buf].filetype)
      or vim.bo[buf].filetype,
    text = CV.text(buf),
  }
  jnv.send(client, "textDocument/didOpen", { textDocument = td })
  if st.twin then
    jnv.send(client, "textDocument/didOpen", { textDocument = vim.tbl_extend("force", td, { uri = st.uri }) })
  end
end

NOTIFY["textDocument/didOpen"] = function(client, jnv, params, bufnr)
  local uri = params.textDocument.uri
  local buf = given_buf(uri, bufnr)
  if not buf or uri ~= vim.uri_from_bufnr(buf) then return nil end
  local old = jnv.bufs[buf]
  if old and old.mode == "notebook" and old.detached and not old.closed then
    resume(client, jnv, buf, old)
    fire_notify(client, buf, "textDocument/didOpen", params)
    return false
  end
  if old and old.mode == "notebook" and not old.closed then NBP.close(client, jnv, buf, old) end
  local st = track(jnv, buf, M._new_state(client, buf))
  if st.mode == "notebook" then
    open_notebook(client, jnv, buf, st)
    fire_notify(client, buf, "textDocument/didOpen", params)
    return false
  end
  hold(st, CV.layout(buf), params.textDocument.version)
  watch_state(client, jnv, buf, st)
  return copy_params(params, { text = CV.text(buf), uri = st.server_uri })
end

NOTIFY["textDocument/didChange"] = function(client, jnv, params, bufnr)
  local uri = params.textDocument.uri
  local buf = resolve_buf(jnv, uri, bufnr)
  if not buf then
    -- the buffer of a notebook the server holds as a notebook is gone, with
    -- a change of Neovim's still on its way
    local _, gone = state_of_uri(jnv, uri)
    if gone and gone.mode == "notebook" then return false end
    return nil
  end
  local st = jnv.bufs[buf]
  local first = st == nil
  if first then
    -- the first message about this document the bridge sees: a client that
    -- was attached before it was installed. The whole code view goes.
    st = track(jnv, buf, M._new_state(client, buf))
  end
  if st.mode == "notebook" then
    if uri ~= st.uri then return nil end
    if first then
      open_foreign(client, jnv, buf, st)
    elseif st.closed then
      -- the notebook was closed on the server (a reload of the buffer):
      -- Neovim's change is the sign it is there again
      if st.closing then return false end
      st = track(jnv, buf, M._new_state(client, buf))
      open_notebook(client, jnv, buf, st)
    else
      sync_notebook(client, jnv, buf, st)
    end
    fire_notify(client, buf, "textDocument/didChange", params)
    return false
  end
  if st.mode ~= "text" or uri ~= st.uri or not CV.text_lines(buf) then return nil end
  if first and st.server_uri ~= st.uri then
    reopen_as_server_doc(client, jnv, buf, st, params.textDocument.version)
    return false
  end
  watch_state(client, jnv, buf, st)
  local p = M._change_params(client, buf, st, params)
  if p ~= nil then return p end
  -- only the plugin drew: the server is sent nothing. What Neovim asks after a change (semantic tokens, inlay hints,
  -- a pull) is asked as after a change that was sent, and the diagnostics the server published go on the rows now.
  fire_notify(client, buf, "textDocument/didChange", params)
  relay_diagnostics(client, jnv, buf, st)
  return false
end

NOTIFY["textDocument/didSave"] = function(client, jnv, params, bufnr)
  local buf = resolve_buf(jnv, params.textDocument.uri, bufnr)
  local st = buf and jnv.bufs[buf]
  if st and st.mode == "notebook" and params.textDocument.uri == st.uri then
    NBP.save(client, jnv, st)
    return false
  end
  if not st or st.mode ~= "text" or params.textDocument.uri ~= st.uri then return nil end
  if params.text == nil and st.server_uri == st.uri then return nil end
  local p = copy_params(params, { uri = st.server_uri })
  -- (a twin always gets the text: a server that reads the saved file
  -- instead would read the notebook's JSON into it)
  if params.text ~= nil or st.twin then
    -- the text the server holds, unless the code changed since (a change Neovim has not sent yet, an edit of the
    -- save's own): then the code view of the notebook as saved, which the change on its way brings to the server
    local lay = CV.layout(buf)
    if st.held and lay and st.held.key == CV.code_key(lay) then
      p.text = held_text(st)
    else
      p.text = CV.text(buf)
    end
  end
  return p
end

-- The close of the document a state was made for (at a reload, a
-- :bdelete, a rename's old name): the state goes, and the server is told
-- the name it knows the document by.
NOTIFY["textDocument/didClose"] = function(client, jnv, params, bufnr)
  local uri = params.textDocument.uri
  local buf, st
  if bufnr and bufnr ~= 0 and jnv.bufs[bufnr] and jnv.bufs[bufnr].uri == uri then
    buf, st = bufnr, jnv.bufs[bufnr]
  else
    buf, st = state_of_uri(jnv, uri)
  end
  if not buf then return nil end
  -- the client was detached from a notebook it holds open: whether the notebook
  -- is closed on the server is decided after the unload (finish_detach)
  if st.mode == "notebook" and st.detached and not st.closed then
    st.close_dropped = true
    return false
  end
  jnv.bufs[buf] = nil
  if st.mode == "notebook" then
    -- the notebook, not the text document, is what the server holds (and
    -- after a close of the bridge's own, Neovim's is the message it answers)
    NBP.close(client, jnv, buf, st)
    return false
  end
  if st.server_uri ~= uri then return copy_params(params, { uri = st.server_uri }) end
  return nil
end

-- Any other message about a notebook's document (willSave): the name the
-- server knows it by.
local function rename_only(client, jnv, params) -- luacheck: ignore client
  local _, st = state_of_uri(jnv, params.textDocument.uri)
  -- a notebook server is told nothing about the notebook's own document
  if st and st.mode == "notebook" then return false end
  if not jnv.mapped then return nil end
  local s = jnv.fwd[params.textDocument.uri]
  if not s or not st or st.server_uri ~= s then return nil end
  return copy_params(params, { uri = s })
end

-- A request that is answered here: the handler is called with nil, as a
-- server with nothing to say would.
local function answer_nil(client, method, params, handler, buf)
  local h = handler or client.handlers[method] or vim.lsp.handlers[method]
  if h then
    vim.schedule(function()
      h(nil, nil, {
        method = method, client_id = client.id, bufnr = buf, params = params,
        version = vim.lsp.util.buf_versions[buf],
      })
    end)
  end
  return true, 0
end

local function wrap_notify(jnv, orig)
  jnv.send = function(self, method, params) return orig(self, method, params) end
  return function(self, method, params, bufnr)
    if type(params) == "table" and type(params.textDocument) == "table" then
      local h = NOTIFY[method] or rename_only
      local ok, p = pcall(h, self, jnv, params, bufnr)
      if not ok then contain(method, p)
      elseif p == false then return true
      elseif p ~= nil then
        params = p
        -- a server shown the code view twice: the twin gets the same message
        -- under the notebook's own name, right after the `.R` one
        local twin = jnv.twins[p.textDocument.uri]
        if twin then
          local sent = orig(self, method, p, bufnr)
          orig(self, method, copy_params(p, { uri = twin }), bufnr)
          return sent
        end
      elseif jnv.twin_uris[params.textDocument.uri] then
        -- Neovim's own message about a twin's name that no state put into
        -- the code view (the buffer's raw rows, a late change of a buffer
        -- that is gone) would put other text in the twin: held back
        return true
      end
    end
    return orig(self, method, params, bufnr)
  end
end

-- The handler of a request to a server that knows a notebook under another
-- name: the answer gets the notebook's names back, and the handler sees the
-- params Neovim made.
local function mapped_handler(jnv, inner, params)
  return function(err, result, ctx, ...)
    if type(result) == "table" then
      local ok, e = pcall(walk_back_once, jnv, result)
      if not ok then contain("answer", e) end
    end
    if type(ctx) == "table" then ctx.params = params end
    return inner(err, result, ctx, ...)
  end
end

-- Did the client tell its server it can pull diagnostics? A client jupynvim
-- starts does not (lsp/init.lua), so its server pushes them.
local function announces_pull(client)
  local td = client.capabilities and client.capabilities.textDocument
  return type(td) == "table" and td.diagnostic ~= nil
end

-- The methods answered nil because no translation exists for them, logged
-- once each (a user whose server announces codeLens sees it never come).
local unmodeled_logged = {}
local function log_unmodeled(client, method)
  if unmodeled_logged[method] then return end
  unmodeled_logged[method] = true
  pcall(function()
    require("jupynvim.log").info("lsp: " .. method .. " has no translation for the cells of a notebook and is"
      .. " answered with no result (first asked of " .. tostring(client.name) .. ")")
  end)
end

-- What a request about a notebook needs before it is split into cells: the
-- cells the server holds are the buffer's now (Neovim's own change is
-- debounced; a request waits for no one). The layout is the same object while
-- nothing changed, so the check costs nothing then.
local function server_in_step(client, jnv, buf, st)
  local lay = CV.layout(buf)
  if st.req_lay == lay then return end
  sync_notebook(client, jnv, buf, st)
  st.req_lay = CV.layout(buf)
end

local REQUEST_CANCELLED = -32800

-- Does the server of `client` answer `method` for `buf`?
local function supports(client, method, buf)
  local ok, r = pcall(client.supports_method, client, method, buf)
  return ok and r == true
end

-- A request of `spec` (lsp/translate.lua) about notebook buffer `buf`: one
-- request to the server for each cell it concerns (none: answered nil, the
-- server is not asked), and when every one has answered the join of the
-- answers is handed to Neovim's handler, once, as the answer of the request.
-- A join that needs more from the server first (TR.more) gets its requests
-- sent and is joined again with their answers. The id returned is the first
-- part's; cancelling it cancels every part still out.
local function translated_request(client, jnv, orig, buf, st, spec, method, params, handler)
  local inner = handler or client.handlers[method] or vim.lsp.handlers[method]
  server_in_step(client, jnv, buf, st)
  if st.closed then return answer_nil(client, method, params, handler, buf) end
  local ctx = TR.context(jnv, buf, st, client.offset_encoding)
  -- a split may leave out a request the server does not answer (formatting)
  if ctx then ctx.supports = function(m) return supports(client, m, buf) end end
  local parts = ctx and spec.split(ctx, params) or {}
  local n = #parts
  if n == 0 then return answer_nil(client, method, params, handler, buf) end
  local hctx = { method = method, client_id = client.id, bufnr = buf, params = params,
                 version = vim.lsp.util.buf_versions[buf] }
  local answers, pending, first_err, cancelled, finished = {}, n, nil, nil, false
  local ids, first_id = {}, nil
  local list = {}
  local follow
  -- the join of the answers with the cells as they are now (the buffer may
  -- have changed while the server answered); `extra` the answers of the
  -- join's own further requests
  local function conclude(extra)
    if cancelled then return inner(cancelled, nil, hctx) end
    if #list == 0 and first_err then return inner(first_err, nil, hctx) end
    local jctx = TR.context(jnv, buf, st, client.offset_encoding)
    local result
    if jctx and not st.closed then
      jctx.supports = function(m) return supports(client, m, buf) end
      jctx.edit_version = nb_edit_version
      for _, a in ipairs(list) do
        if a.uri then a.cell = jctx.cell_by_uri[a.uri] end
      end
      local kept = {}
      for _, a in ipairs(list) do
        if a.cell or not a.uri then kept[#kept + 1] = a end
      end
      local more_kept
      if extra then
        more_kept = {}
        for _, x in ipairs(extra) do
          x.cell = x.uri and jctx.cell_by_uri[x.uri]
          if x.cell then more_kept[#more_kept + 1] = x end
        end
      end
      local ok, r = pcall(spec.join, jctx, kept, more_kept)
      if not ok then
        contain(method, r)
      elseif TR.is_more(r) then
        if not extra and #r.parts > 0 then return follow(r.parts) end
      else
        result = r
        -- what the join left of another file or of the disk reading of a notebook
        if TR.cross[method] and type(r) == "table" then
          local okp, placed = pcall(TR.place, jnv, method, r)
          if okp then result = placed else contain(method, placed) end
        end
      end
    end
    return inner(nil, result, hctx)
  end
  -- the further requests of a join, sent like the parts; the handler waits
  -- for all of them
  follow = function(more)
    -- the server is asked about the cells the join placed against
    server_in_step(client, jnv, buf, st)
    local got_more, left, fids, over = {}, #more, {}, false
    local function step()
      left = left - 1
      if left > 0 or over then return end
      over = true
      if first_id then jnv.groups[first_id] = nil end
      local extra = {}
      for k = 1, #more do
        if got_more[k] then extra[#extra + 1] = got_more[k] end
      end
      conclude(extra)
    end
    for k, part in ipairs(more) do
      local done = false
      local function got(err, result)
        if done then return end
        done = true
        if err then
          if err.code == REQUEST_CANCELLED then cancelled = cancelled or err end
        else
          got_more[k] = { cell = part.cell, uri = part.uri, key = part.key, result = result }
        end
        step()
      end
      local ok, id = orig(client, part.method or method, part.params, got, buf)
      if ok then
        fids[#fids + 1] = id
      elseif not done then
        -- not sent: no answer, which tells the join nothing
        done = true
        step()
      end
    end
    if first_id and not over then jnv.groups[first_id] = fids end
  end
  local function finish()
    if finished then return end
    finished = true
    if first_id then jnv.groups[first_id] = nil end
    if not inner then return end
    for i = 1, n do
      if answers[i] then list[#list + 1] = answers[i] end
    end
    return conclude(nil)
  end
  for i, part in ipairs(parts) do
    local done = false
    local function got(err, result)
      if done then return end
      done = true
      if err then
        if err.code == REQUEST_CANCELLED then cancelled = cancelled or err else first_err = first_err or err end
      else
        answers[i] = { cell = part.cell, uri = part.uri, params = part.params, result = result }
      end
      pending = pending - 1
      if pending == 0 then finish() end
    end
    local ok, id = orig(client, part.method or method, part.params, got, buf)
    if ok then
      ids[#ids + 1] = id
      first_id = first_id or id
    else
      got(nil, nil)
    end
  end
  if #ids == 0 then return false end
  hctx.request_id = first_id
  if #ids > 1 and not finished then jnv.groups[first_id] = ids end
  return true, first_id
end

-- A request about the document of a notebook the server holds as a notebook:
-- the pull is one pull per cell, a request with a translation (lsp/translate.lua)
-- goes to the cells it concerns, everything else is answered nil here (the
-- server has no text document of that name).
local function notebook_request(client, jnv, orig, buf, st, method, params, handler, bufnr)
  if method == "textDocument/diagnostic" then
    if not st.closed and announces_pull(client) then
      return NBP.pull(client, jnv, orig, buf, st, params, handler, bufnr)
    end
    return answer_nil(client, method, params, handler, buf)
  end
  local spec = TR.methods[method]
  if spec and spec.kind ~= "server" and not st.closed then
    return translated_request(client, jnv, orig, buf, st, spec, method, params, handler)
  end
  if not spec then log_unmodeled(client, method) end
  return answer_nil(client, method, params, handler, buf)
end

-- The handler of a request whose answer can name a notebook's cells or files
-- (TR.cross): Neovim's handler gets the answer placed on the notebook's rows.
local function place_handler(jnv, method, inner)
  return function(err, result, ctx, ...)
    if type(result) == "table" then
      local ok, placed = pcall(TR.place, jnv, method, result)
      if ok then result = placed else contain(method, placed) end
    end
    return inner(err, result, ctx, ...)
  end
end

-- ── a rename changes every occurrence the server resolves to the declaration ──
--
-- A server may leave an open notebook out of a rename's edit (pyright names
-- mod.py alone when the name is defined there, though its references name the
-- notebook's rows). For each notebook the client holds that the edit names on
-- no row and whose code cells hold the old name at identifier boundaries:
--   rename from that notebook   one textDocument/references request at the
--                               same place (includeDeclaration): its ranges in
--                               that notebook become edits to the new name;
--   rename from another buffer  one textDocument/definition request at the
--                               rename's place and one per occurrence of the
--                               old name in the notebook, all at once: each
--                               occurrence whose definition is the rename's
--                               place's definition gets the edit; one
--                               answered otherwise, or not at all, stays.

local function is_word_byte(c) return c ~= "" and c:find("^[%w_\128-\255]") ~= nil end

-- the units of the server's offset encoding in a row's first `n` bytes
local function units_of(line, n, enc)
  local head = line:sub(1, n)
  if not head:find("[\128-\255]") then return n end
  return vim.str_utfindex(head, enc)
end

-- the identifier at `pos` of loaded buffer `buf`
local function word_at_pos(buf, pos, enc)
  if not (api.nvim_buf_is_loaded(buf) and type(pos) == "table" and type(pos.line) == "number"
      and type(pos.character) == "number" and pos.line >= 0) then
    return nil
  end
  local line = api.nvim_buf_get_lines(buf, pos.line, pos.line + 1, false)[1]
  if not line then return nil end
  local b = pos.character
  if line:find("[\128-\255]") then b = vim.str_byteindex(line, enc, math.max(pos.character, 0), false) end
  b = math.min(math.max(b, 0), #line)
  local s, e = b, b
  while s > 0 and is_word_byte(line:sub(s, s)) do s = s - 1 end
  while e < #line and is_word_byte(line:sub(e + 1, e + 1)) do e = e + 1 end
  if e == s then return nil end
  return line:sub(s + 1, e)
end

-- { { row, character } ... } of every occurrence of `word` at identifier
-- boundaries in the code rows of notebook buffer `buf`
local function word_places(buf, word, enc)
  local lay = CV.layout(buf)
  local out = {}
  if not lay then return out end
  for _, cell in ipairs(lay.cells) do
    if cell.type == "code" then
      local rows = api.nvim_buf_get_lines(buf, cell.start, cell.stop, false)
      for i, line in ipairs(rows) do
        local from = 1
        while true do
          local a, b = line:find(word, from, true)
          if not a then break end
          if not is_word_byte(a > 1 and line:sub(a - 1, a - 1) or "") and not is_word_byte(line:sub(b + 1, b + 1)) then
            out[#out + 1] = { cell.start + i - 1, units_of(line, a - 1, enc) }
          end
          from = a + 1
        end
      end
    end
  end
  return out
end

-- the places a definition answer names, as one comparable string, or nil
local function definition_key(res)
  if type(res) ~= "table" then return nil end
  local list = (res.uri ~= nil or res.targetUri ~= nil) and { res } or res
  local keys = {}
  for _, l in ipairs(list) do
    local uri = type(l) == "table" and (l.targetUri or l.uri)
    local r = type(l) == "table" and (l.targetSelectionRange or l.targetRange or l.range)
    if type(uri) == "string" and type(r) == "table" and type(r.start) == "table" and type(r["end"]) == "table"
        and type(r.start.line) == "number" and type(r["end"].line) == "number" then
      keys[#keys + 1] = uri .. "@" .. TR.range_key(r)
    end
  end
  if #keys == 0 then return nil end
  table.sort(keys)
  return table.concat(keys, "|")
end

-- Complete the placed rename edit `result` of `params`, asked about buffer
-- `origin`. Returns true when requests were sent (`finish(result)` is called
-- once, with the completed edit, when they have all answered), false when
-- there is nothing to complete (the caller hands `result` on).
local function rename_more(client, jnv, params, origin, result, finish, lay0)
  if type(result) ~= "table" or type(params.newName) ~= "string" or next(jnv.bufs) == nil then return false end
  local enc = client.offset_encoding or "utf-16"
  -- the place of the rename is a row of the layout the buffer had when it was asked (`lay0`); outputs may have
  -- moved it since
  local position = params.position
  if lay0 and api.nvim_buf_is_valid(origin) and type(position) == "table" and type(position.line) == "number" then
    local now = CV.layout(origin)
    local f = now and CV.map(lay0, now) or CV.IDENTITY
    if f ~= CV.IDENTITY then
      local row = f(position.line)
      if row == nil then return false end
      position = { line = row, character = position.character }
    end
  end
  local old = word_at_pos(origin, position, enc)
  if not old or old == params.newName then return false end
  local cands = {}
  for b, st in pairs(jnv.bufs) do
    if not st.closed and api.nvim_buf_is_loaded(b) and Notebook.get(b) and not TR.edit_names(result, st.uri) then
      local places = word_places(b, old, enc)
      if #places > 0 then
        -- (the layout the places are rows of, and the code they are in: outputs that arrive while the requests below
        -- are out move the rows and change nothing else; a change of code drops the edits, as on a file)
        local lay = CV.layout(b)
        cands[#cands + 1] = { buf = b, st = st, places = places, lay = lay, key = CV.code_key(lay) }
      end
    end
  end
  if #cands == 0 then return false end
  local answers, pending, sealed, concluded = {}, 0, false, false
  local need_origin_def = false
  -- the layouts of the text-mode notebooks when each answer came (its rows are the ones of those layouts)
  local frames = {}
  local function frames_now()
    local out = {}
    for b, st in pairs(jnv.bufs) do
      if st.mode == "text" and not st.closed and api.nvim_buf_is_valid(b) then
        out[#out + 1] = { b = b, st = st, lay = CV.layout(b) }
      end
    end
    return out
  end
  -- the answer of `key` with its rows moved to the layouts the notebooks have now
  local function answer_now(key)
    local res = answers[key]
    if type(res) ~= "table" or not frames[key] then return res end
    for _, e in ipairs(frames[key]) do
      if res ~= nil and api.nvim_buf_is_valid(e.b) then
        local g = CV.map(e.lay, CV.layout(e.b))
        if g ~= CV.IDENTITY then res = RM.result(res, g, nil, uri_set(e.st), nil, nil) end
      end
    end
    return res
  end
  local function conclude()
    if concluded then return end
    concluded = true
    local base = definition_key(answer_now("origin"))
    local len = units_of(old, #old, enc)
    for _, c in ipairs(cands) do
      local edits = {}
      local now = api.nvim_buf_is_valid(c.buf) and CV.layout(c.buf)
      if now and CV.code_key(now) == c.key then
        if c.buf == origin then
          local refs = answer_now("refs" .. c.buf)
          local seen = {}
          for _, l in ipairs(type(refs) == "table" and (refs.uri and { refs } or refs) or {}) do
            local r = type(l) == "table" and l.uri == c.st.uri and l.range
            if type(r) == "table" and type(r.start) == "table" and type(r["end"]) == "table"
                and not seen[TR.range_key(r)] then
              seen[TR.range_key(r)] = true
              edits[#edits + 1] = { range = r, newText = params.newName }
            end
          end
        elseif base then
          local g0 = CV.map(c.lay, now)
          for i, pl in ipairs(c.places) do
            local row = g0(pl[1])
            if row ~= nil and definition_key(answer_now(c.buf .. ":" .. i)) == base then
              edits[#edits + 1] = {
                range = { start = { line = row, character = pl[2] }, ["end"] = { line = row, character = pl[2] + len } },
                newText = params.newName,
              }
            end
          end
        end
      end
      if #edits > 0 then
        if type(result.documentChanges) == "table" and #result.documentChanges > 0 then
          result.documentChanges[#result.documentChanges + 1] = {
            textDocument = { uri = c.st.uri, version = vim.lsp.util.buf_versions[c.buf] }, edits = edits,
          }
        else
          if type(result.changes) ~= "table" then result.changes = {} end
          result.changes[c.st.uri] = edits
        end
      end
    end
    finish(result)
  end
  local function ask(key, method, p, buf)
    pending = pending + 1
    local done = false
    local function got(err, res)
      if done then return end
      done = true
      if not err then
        answers[key] = res
        frames[key] = frames_now()
      end
      pending = pending - 1
      if sealed and pending == 0 then conclude() end
    end
    local ok, sent = pcall(client.request, client, method, p, got, buf)
    if not (ok and sent) and not done then
      done = true
      pending = pending - 1
    end
  end
  for _, c in ipairs(cands) do
    if c.buf == origin then
      if supports(client, "textDocument/references", c.buf) then
        ask("refs" .. c.buf, "textDocument/references",
          { textDocument = { uri = c.st.uri }, position = position, context = { includeDeclaration = true } }, c.buf)
      end
    elseif supports(client, "textDocument/definition", c.buf) then
      need_origin_def = true
      for i, pl in ipairs(c.places) do
        ask(c.buf .. ":" .. i, "textDocument/definition",
          { textDocument = { uri = c.st.uri }, position = { line = pl[1], character = pl[2] } }, c.buf)
      end
    end
  end
  if need_origin_def then
    ask("origin", "textDocument/definition", { textDocument = params.textDocument, position = position }, origin)
  end
  sealed = true
  if pending == 0 then
    if next(answers) == nil and not concluded then
      -- nothing was asked (the server answers none of these): the edit as it is
      return false
    end
    conclude()
  end
  return true
end

M._rename_more = rename_more

-- The handler of a rename: the answer is completed by rename_more before
-- Neovim's handler gets it.
local function rename_handler(client, jnv, params, bufnr, inner)
  -- the layout of the notebook the rename was asked in, when it was asked
  local asked_in = bufnr
  if asked_in == nil or asked_in == 0 then asked_in = api.nvim_get_current_buf() end
  local lay0 = Notebook.get(asked_in) and CV.layout(asked_in) or nil
  return function(err, result, ctx, ...)
    if err or type(result) ~= "table" then return inner(err, result, ctx, ...) end
    local origin = asked_in
    local args = vim.F.pack_len(...)
    local ok, took = pcall(rename_more, client, jnv, params, origin, result, function(done)
      return inner(nil, done, ctx, vim.F.unpack_len(args))
    end, lay0)
    if not ok then
      contain("textDocument/rename", took)
      return inner(err, result, ctx, ...)
    end
    if not took then return inner(err, result, ctx, ...) end
  end
end

-- ── the rows between a text-mode server and the notebook ────────────────────

-- the buffer and state of the text-mode notebook the client holds under document `uri`
local function text_state_of_uri(jnv, uri)
  local b, st = state_of_uri(jnv, uri)
  if st and st.mode == "text" and st.held and not st.closed then return b, st end
  return nil
end

-- The text-mode notebook a request is about: the document of its params, the document of the `item` of a call or
-- type hierarchy request, or, for a request with no document of its own (the resolves), the buffer it was made for.
local function asked_state(jnv, method, params, bufnr)
  local uri = type(params.textDocument) == "table" and params.textDocument.uri or nil
  if uri == nil and type(params.item) == "table" then uri = params.item.uri end
  if type(uri) == "string" then return text_state_of_uri(jnv, uri) end
  if method:sub(-8) == "/resolve" then
    local b = bufnr
    if b == nil or b == 0 then b = api.nvim_get_current_buf() end
    local st = jnv.bufs[b]
    if st and st.mode == "text" and st.held and not st.closed then return b, st end
  end
  return nil
end

-- `action` (a code action Neovim sends back to codeAction/resolve) with each TextDocumentEdit whose version the bridge
-- changed carrying the server's own again (a copy of what changes; `action` itself is left as it is)
local function with_server_versions(action)
  local edit = type(action.edit) == "table" and action.edit
  local dcs = edit and type(edit.documentChanges) == "table" and edit.documentChanges
  if not dcs then return action end
  local list
  for i, ch in ipairs(dcs) do
    local v = type(ch) == "table" and server_version[ch]
    if v ~= nil then
      list = list or vim.list_slice(dcs, 1, #dcs)
      local td = {}
      for k, x in pairs(ch.textDocument) do td[k] = x end
      td.version = v
      local c2 = {}
      for k, x in pairs(ch) do c2[k] = x end
      c2.textDocument = td
      list[i] = c2
    end
  end
  if not list then return action end
  local e2, a2 = {}, {}
  for k, x in pairs(edit) do e2[k] = x end
  e2.documentChanges = list
  for k, x in pairs(action) do a2[k] = x end
  a2.edit = e2
  return a2
end

-- What a request about text-mode notebooks needs before it is sent and when it is answered: returns the params to
-- send (the rows of the layout the server holds), the snapshot of the layouts the server holds { { b, st, lay } ... }
-- (the answer's rows are moved from them to the layouts now) and the entry of the notebook asked about; or false when
-- the request has no place on the server (answered nil without asking it).
local function text_rows(client, jnv, method, params, bufnr)
  local snap, asked
  local b, st = asked_state(jnv, method, params, bufnr)
  if st then
    flush_changes(client, b)
    local now = CV.layout(b)
    if not now or not st.held then
      st = nil
    else
      asked = { b = b, st = st, lay = st.held.lay }
      -- (an item sent back to a resolve is on the rows it was handed to Neovim with, which the plugin may have moved
      -- since: a code action picked from its menu while a cell printed; its TextDocumentEdits get back the versions
      -- the server gave them)
      local from = method == "completionItem/resolve" and st.comp_lay
          or method:sub(-8) == "/resolve" and ED.stamped_layout(params, b) or now
      if method == "codeAction/resolve" then params = with_server_versions(params) end
      local f = CV.map(from, st.held.lay)
      if f ~= CV.IDENTITY then
        local p = RM.params(params, f, uri_set(st), st.uri)
        if p == nil then return false, b end
        params = p
      end
      if type(params.textDocument) == "table" and type(params.position) == "table"
          and type(params.position.line) == "number" and params.position.line >= #st.held.lines then
        return false, b
      end
    end
  end
  if TR.cross[method] then
    for ob, ost in pairs(jnv.bufs) do
      if ost.mode == "text" and ost.held and not ost.closed and not (asked and asked.b == ob) then
        snap = snap or {}
        snap[#snap + 1] = { b = ob, st = ost, lay = ost.held.lay }
      end
    end
  end
  if asked then
    snap = snap or {}
    table.insert(snap, 1, asked)
  end
  return params, snap, asked
end


-- ── an edit over rows the plugin drew meanwhile ─────────────────────────────
--
-- A server's edit that replaces several rows of the code it holds (pylsp's rename, one edit for the whole
-- document) is made against those rows alone. When the notebook's layout moved since (an output arrived),
-- the rows between the edit's ends now hold rows the server never saw (the code view shows them blank), and
-- an edit moved as one range would replace them with what the server wrote. So each such edit is written first
-- as what it changes in the rows the server held (ED.by_hunks: ED.hunks of those rows and the rows the edit makes of
-- them, one edit of whole rows for each hunk); the rows of those edits are moved to the layout now as any other.
M._exact_list = ED.by_hunks

-- every list of TextEdits of `result` that is about a document of `uris`
local function exact_result(result, lay, enc, uris, doc)
  if type(result) ~= "table" then return end
  each_edit_lists(result, uris, function(list) ED.by_hunks(list, lay, enc) end)
  if doc and result[1] ~= nil and type(result[1]) == "table" and result[1].range ~= nil and result[1].newText ~= nil then
    ED.by_hunks(result, lay, enc)
  end
end

-- The handler of a request about text-mode notebooks: the answer's rows are moved from the layouts the servers held
-- when it was sent to the buffers' layouts now, and Neovim's handler gets the params Neovim made.
local function rows_handler(inner, snap, asked, method, orig_params, sent, enc)
  return function(err, result, ctx, ...)
    if type(result) == "table" then
      for _, e in ipairs(snap) do
        local ok, err2 = pcall(function()
          local now = api.nvim_buf_is_valid(e.b) and CV.layout(e.b)
          if not now then return end
          local f = CV.map(e.lay, now)
          if f ~= CV.IDENTITY then
            exact_result(result, e.lay, enc, uri_set(e.st), e == asked)
            result = RM.result(result, f, e == asked and e.st.uri or nil, uri_set(e.st), method, sent)
          end
          -- an edit the server computed on the code that is the notebook's code now carries the changedtick
          if result ~= nil and EDIT_ANSWERS[method] then
            for_edit_lists(result, function(list) fresh_edit_versions(list, e.st, e.b) end)
          end
          -- the edits are on the rows of the buffer now: stamped, for the moment Neovim applies them
          if result ~= nil then stamp_answer(result, method, e.st, e.b, enc, e == asked) end
        end)
        if not ok then contain(method, err2) end
        if result == nil then break end
      end
    end
    if asked and type(ctx) == "table" then ctx.params = orig_params end
    return inner(err, result, ctx, ...)
  end
end

-- ── semantic tokens of a text-mode notebook ─────────────────────────────────
--
-- The server's result ids and the edits of a delta answer are about the server's own array of numbers, and the
-- numbers name the rows of the text it holds. The bridge keeps the server's last result (st.tokens = { id, raw,
-- lay }) and hands Neovim the full data with its rows moved, so Neovim's own copy is in the buffer's rows and a delta
-- request of its own (previousResultId: the id it was given, the server's) is answered with edits of the server's
-- array, applied here to the raw one. A delta request whose previousResultId is not the id of the last result is
-- sent as a full request. An answer to a delta request that is full data is what the protocol allows, and what Neovim
-- reads ("if it's a full response, just use that").
local TOKENS = "textDocument/semanticTokens/"

local function tokens_request(st, method, params)
  if method == TOKENS .. "full/delta" and not (st.tokens and st.tokens.id ~= nil and st.tokens.id == params.previousResultId) then
    return TOKENS .. "full", { textDocument = params.textDocument }
  end
  return method, params
end

local function tokens_handler(inner, asked, method, orig_params)
  local lay_sent = asked.lay
  return function(err, result, ctx, ...)
    if not err and type(result) == "table" then
      local ok, e = pcall(function()
        local st = asked.st
        local now = api.nvim_buf_is_valid(asked.b) and CV.layout(asked.b)
        local f = now and CV.map(lay_sent, now) or CV.IDENTITY
        if method == TOKENS .. "range" then
          if f ~= CV.IDENTITY and type(result.data) == "table" then
            result = vim.tbl_extend("force", {}, result, { data = RM.tokens(result.data, f) })
          end
          return
        end
        local raw
        if type(result.edits) == "table" then
          if st.tokens then raw = RM.apply_token_edits(st.tokens.raw, result.edits) end
        elseif type(result.data) == "table" then
          raw = result.data
        end
        if raw then
          st.tokens = { id = result.resultId, raw = raw, lay = lay_sent }
          result = { resultId = result.resultId, data = f == CV.IDENTITY and raw or RM.tokens(raw, f) }
        end
      end)
      if not ok then contain(method, e) end
    end
    if type(ctx) == "table" then ctx.params = orig_params end
    return inner(err, result, ctx, ...)
  end
end

-- The report a text-mode server answered to Neovim's pull of text-mode state `st` of buffer `b` (its rows already on
-- the layout now: rows_handler), without the diagnostics the code view made up. A server answers `unchanged` when the
-- text it holds did not change (nothing is sent to it for the plugin's drawing), and Neovim then keeps the items of
-- the last full report on the rows they had: so the items of the last full report are kept with the layout they
-- were placed on (st.pull), and an `unchanged` report becomes the full report of those items on the rows now when
-- the rows moved since.
local function pulled_report(b, st, result, enc)
  if result.kind == "unchanged" then
    local last, now = st.pull, CV.layout(b)
    if not (last and now and last.id == result.resultId and last.lay.sig ~= now.sig) then return result end
    local items = RM.result(vim.deepcopy(last.items), CV.map(last.lay, now), st.uri, uri_set(st),
      "textDocument/diagnostic", nil) or {}
    st.pull = { id = result.resultId, items = items, lay = now }
    return { kind = "full", resultId = result.resultId, items = items }
  end
  if type(result.items) ~= "table" then return result end
  local kept = M.filter(b, result.items, enc)
  local now = CV.layout(b)
  st.pull = now and result.resultId ~= nil and { id = result.resultId, items = kept, lay = now } or nil
  return vim.tbl_extend("force", {}, result, { items = kept })
end

local function wrap_request(jnv, orig)
  -- the request as the bridge changes it: the handler to call and whether it
  -- is answered here
  local function plan(self, method, params, handler, bufnr)
    if type(params.textDocument) ~= "table" then return handler, nil end
    local uri = params.textDocument.uri
    local b = bufnr
    if b == nil or b == 0 then b = api.nvim_get_current_buf() end
    local st = jnv.bufs[b]
    if not (st and st.mode == "text" and st.uri == uri) then return handler, nil end
    if method == "textDocument/diagnostic" then
      -- Neovim pulls from any server that declares diagnosticProvider; one
      -- that was told this client does not pull is pushing (ruff declares the
      -- provider and pushes), and a pull would show every diagnostic twice
      if not announces_pull(self) then return handler, b end
      local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
      if not inner then return handler, nil end
      return function(err, result, ctx, ...)
        if type(result) == "table" then
          local ok, r = pcall(pulled_report, b, st, result, self.offset_encoding)
          if ok then result = r else contain(method, r) end
        end
        return inner(err, result, ctx, ...)
      end, nil
    end
    return handler, nil
  end
  return function(self, method, params, handler, bufnr)
    local spec = type(method) == "string" and TR.methods[method]
    if type(params) == "table" and method ~= "textDocument/diagnostic" and next(jnv.bufs) ~= nil then
      -- the handler of a request about a notebook gets the version and the rows of now when only the plugin drew
      -- (the last step of the answer: in front of Neovim's own handler). Not a pull of diagnostics: Neovim reads no
      -- version of it, and the pull of a notebook (lsp/notebook.lua) takes a request with no handler for Neovim's own
      local b = bufnr
      if b == nil or b == 0 then b = api.nvim_get_current_buf() end
      local st = jnv.bufs[b]
      if st and not st.closed then handler = fresh_handler(self, method, params, handler, b, st) end
    end
    if method == "textDocument/rename" and type(params) == "table" and next(jnv.bufs) ~= nil then
      local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
      if inner then handler = rename_handler(self, jnv, params, bufnr, inner) end
    end
    if spec and spec.kind == "resolve" and type(params) == "table" then
      -- a request with no document of its own, about the buffer it was made for
      local b = bufnr
      if b == nil or b == 0 then b = api.nvim_get_current_buf() end
      local st = jnv.bufs[b]
      if st and st.mode == "notebook" and not st.closed then
        local ok, r1, r2 = pcall(translated_request, self, jnv, orig, b, st, spec, method, params, handler)
        if ok then return r1, r2 end
        contain(method, r1)
        return answer_nil(self, method, params, handler, b)
      end
    end
    if type(params) == "table" and type(params.textDocument) == "table" and type(method) == "string"
        and method:sub(1, 13) == "textDocument/" then
      local b, st = state_of_uri(jnv, params.textDocument.uri)
      if st and st.mode == "notebook" then
        local ok, r1, r2 = pcall(notebook_request, self, jnv, orig, b, st, method, params, handler, bufnr)
        if ok then return r1, r2 end
        contain(method, r1)
        return answer_nil(self, method, params, handler, b)
      end
    end
    if TF().FORMAT[method] and type(params) == "table" and type(params.textDocument) == "table" then
      -- a text-mode server's formatting is asked about a format document that holds the marked view, never about the
      -- notebook (lsp/textformat.lua): the answer is placed on the cells by the marks it keeps
      local b = bufnr
      if b == nil or b == 0 then b = api.nvim_get_current_buf() end
      local st = jnv.bufs[b]
      if st and st.mode == "text" and not st.closed and params.textDocument.uri == st.uri then
        local ok, r1, r2 = pcall(TF().request, self, jnv, orig, b, st, method, params, handler, bufnr)
        if ok and r1 ~= nil then return r1, r2 end
        if not ok then contain(method, r1) end
      end
    end
    if type(params) == "table" then
      local params0 = params
      -- the rows of a text-mode notebook: to the layout the server holds (and back in the answer)
      local snap, asked
      if type(method) == "string" and next(jnv.bufs) ~= nil then
        local okr, r1, r2, r3 = pcall(text_rows, self, jnv, method, params, bufnr)
        if not okr then
          contain(method, r1)
        elseif r1 == false then
          return answer_nil(self, method, params0, handler, r2)
        else
          params, snap, asked = r1, r2, r3
        end
      end
      local ok, h, answer_buf = pcall(plan, self, method, params, handler, bufnr)
      if not ok then
        contain(method, h)
      else
        handler = h
        if answer_buf then return answer_nil(self, method, params0, handler, answer_buf) end
      end
      if TR.cross[method] then
        local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
        if inner then handler = place_handler(jnv, method, inner) end
      end
      if asked and method:sub(1, #TOKENS) == TOKENS then
        local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
        if inner then
          handler = tokens_handler(inner, asked, method, params0)
          method, params = tokens_request(asked.st, method, params)
        end
      elseif snap then
        local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
        if inner then handler = rows_handler(inner, snap, asked, method, params0, params, self.offset_encoding) end
      end
      if jnv.mapped then
        local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
        local okm, sent = pcall(to_server, jnv, params)
        if not okm then
          contain(method, sent)
        elseif inner then
          handler = mapped_handler(jnv, inner, params0)
          params = sent
        end
      end
    end
    return orig(self, method, params, handler, bufnr)
  end
end

-- What the server sends on its own (a notification such as
-- publishDiagnostics, a request such as workspace/applyEdit): for a client
-- that knows a notebook under another name, the params get the notebook's
-- names back before any handler runs. (What Neovim answers a server request
-- names no document: applied, success, settings, folders.)
local function wrap_server_messages(client, jnv)
  local notification, server_request = client._notification, client._server_request
  if type(notification) == "function" then
    client._notification = function(self, method, params)
      -- the diagnostics of a twin's `.R` name are not the ones shown (see
      -- document_ext): the twin's own are
      -- (what the server publishes about a format document, lsp/textformat.lua, is no diagnostic of the notebook)
      if method == PUBLISH and type(params) == "table" and TF().is_doc(params.uri) then return end
      if method == PUBLISH and type(params) == "table" and jnv.twins[params.uri] then return end
      if jnv.mapped and type(params) == "table" then
        local ok, e = pcall(walk_back_once, jnv, params)
        if not ok then contain(method, e) end
      end
      return notification(self, method, params)
    end
  end
  if type(server_request) == "function" then
    client._server_request = function(self, method, params)
      if jnv.mapped and type(params) == "table" then
        local ok, e = pcall(walk_back_once, jnv, params)
        if not ok then contain(method, e) end
      end
      return server_request(self, method, params)
    end
  end
end

local function install_publish(client, jnv)
  local prev = client.handlers or {}
  local own = setmetatable({}, { __index = prev })
  -- what the bridge puts on a buffer itself (a notebook's diagnostics, merged
  -- from its cells): through the handler Neovim, or the user, has
  jnv.deliver = function(c, uri, diagnostics)
    local inner = prev[PUBLISH] or vim.lsp.handlers[PUBLISH]
    return inner(nil, { uri = uri, diagnostics = diagnostics }, { method = PUBLISH, client_id = c.id }, nil)
  end
  own[PUBLISH] = function(err, result, ctx, config)
    if type(result) == "table" and type(result.uri) == "string" and type(result.diagnostics) == "table" then
      local ok, handled = pcall(NBP.on_publish, client, jnv, result)
      if not ok then contain(PUBLISH, handled) elseif handled then return end
    end
    if type(result) == "table" and result.uri and type(result.diagnostics) == "table" then
      for b, st in pairs(jnv.bufs) do
        if st.uri == result.uri then
          if st.mode == "text" and api.nvim_buf_is_valid(b) then
            -- the rows of the text the server computed them on (the layout of its version), then the layout now; the
            -- list is kept as the server sent it, to be placed again when only the plugin's drawing moves the rows
            st.pub = result
            local okm, placed = pcall(placed_publish, b, st, result, client.offset_encoding)
            if not okm then
              contain(PUBLISH, placed)
              local ok, kept = pcall(M.filter, b, result.diagnostics, client.offset_encoding)
              if ok then result = vim.tbl_extend("force", {}, result, { diagnostics = kept }) end
            elseif placed == nil then
              return
            else
              result = placed
              st.pub_rows = rows_sig(placed.diagnostics)
            end
          end
          break
        end
      end
    end
    local inner = prev[PUBLISH] or vim.lsp.handlers[PUBLISH]
    return inner(err, result, ctx, config)
  end
  client.handlers = own
end

-- What a server asks of the client about a text-mode notebook (workspace/applyEdit, window/showDocument) names the
-- rows of the text it holds: moved in place to the notebook's layout now, each edit of a versioned TextDocumentEdit
-- from the layout of its version, any other from the one the server holds.
function M._map_server_rows(jnv, method, params)
  if next(jnv.bufs) == nil then return end
  if method == "workspace/applyEdit" then
    local edit = params.edit
    if type(edit) ~= "table" then return end
    if type(edit.changes) == "table" then
      for uri, list in pairs(edit.changes) do
        local b, st = text_state_of_uri(jnv, uri)
        local now = st and api.nvim_buf_is_valid(b) and CV.layout(b)
        local f = now and CV.map(st.held.lay, now)
        if f and f ~= CV.IDENTITY and type(list) == "table" then
          ED.by_hunks(list, st.held.lay, jnv.client.offset_encoding)
          RM.result(list, f, uri, uri_set(st), method, params)
        end
      end
    end
    if type(edit.documentChanges) == "table" then
      for _, ch in ipairs(edit.documentChanges) do
        local td = type(ch) == "table" and ch.textDocument
        if type(td) == "table" and type(td.uri) == "string" and type(ch.edits) == "table" then
          local b, st = text_state_of_uri(jnv, td.uri)
          local now = st and api.nvim_buf_is_valid(b) and CV.layout(b)
          local f = now and CV.map(layout_at(st, td.version), now)
          if f and f ~= CV.IDENTITY then
            ED.by_hunks(ch.edits, layout_at(st, td.version), jnv.client.offset_encoding)
            RM.result(ch.edits, f, td.uri, uri_set(st), method, params)
          end
          -- (the edit of code that is the notebook's code now carries the changedtick)
          if now then fresh_edit_versions({ ch }, st, b) end
        end
      end
    end
  elseif method == "window/showDocument" then
    if type(params.uri) ~= "string" or type(params.selection) ~= "table" then return end
    local b, st = text_state_of_uri(jnv, params.uri)
    local now = st and api.nvim_buf_is_valid(b) and CV.layout(b)
    local f = now and CV.map(st.held.lay, now)
    if f and f ~= CV.IDENTITY then
      params.selection = RM.result(params.selection, f, params.uri, uri_set(st), method, params)
    end
  end
end

-- What the server asks of the client about a cell (workspace/applyEdit,
-- window/showDocument) is translated before Neovim's handler sees it: the
-- edits of a cell become edits of the notebook's buffer, a cell to show
-- becomes the notebook and its row. Params that name no cell go through.
local function install_server_handlers(client, jnv)
  local prev = client.handlers or {}
  local own = setmetatable({}, { __index = prev })
  for method, spec in pairs(TR.methods) do
    if spec.kind == "server" then
      own[method] = function(err, params, ctx, config)
        local inner = prev[method] or vim.lsp.handlers[method]
        if type(params) == "table" then
          local okt, et = pcall(M._map_server_rows, jnv, method, params)
          if not okt then contain(method, et) end
        end
        if type(params) == "table" and next(jnv.cells) ~= nil then
          local ok, mapped = pcall(function()
            local c = spec.context(jnv, params)
            if c then
              c.edit_version = nb_edit_version
              return spec.join(c, params), c.buf
            end
          end)
          if not ok then
            contain(method, mapped)
          elseif mapped then
            params = mapped
          end
        end
        if not inner then return nil end
        return inner(err, params, ctx, config)
      end
    end
  end
  client.handlers = own
end

-- A cancelled request that was sent as several (one per cell) cancels each
-- part that is still out.
local function wrap_cancel(client, jnv)
  local cancel = client.cancel_request
  client.cancel_request = function(self, id)
    local group = jnv.groups[id]
    if not group then return cancel(self, id) end
    jnv.groups[id] = nil
    local r
    for _, i in ipairs(group) do
      if self.requests[i] then r = cancel(self, i) end
    end
    return r
  end
end

-- What a server sends on its own about a document, placed by TR.place before
-- Neovim's handler sees it: the edits of workspace/applyEdit, the document of
-- window/showDocument, the diagnostics of textDocument/publishDiagnostics. A
-- server's own request that leaves nothing to apply is answered as a client
-- that could not do it would.
local function install_message_placers(client, ans)
  local prev = client.handlers or {}
  local own = setmetatable({}, { __index = prev })
  local function table_of() return client._jnv or ans end
  local function handler_of(method) return prev[method] or vim.lsp.handlers[method] end
  own["workspace/applyEdit"] = function(err, params, ctx, config)
    local inner = handler_of("workspace/applyEdit")
    if type(params) == "table" and type(params.edit) == "table" then
      local ok, placed, info = pcall(TR.place, table_of(), "workspace/applyEdit", params)
      if not ok then
        contain("workspace/applyEdit", placed)
      else
        params = placed
        if info and info.left > 0 and not TR.edit_has_text(params.edit) then
          return { applied = false, failureReason = "the edit names documents that are not open or not there any more" }
        end
      end
    end
    if not inner then return nil end
    return inner(err, params, ctx, config)
  end
  own["window/showDocument"] = function(err, params, ctx, config)
    local inner = handler_of("window/showDocument")
    if type(params) == "table" and type(params.uri) == "string" then
      local ok, placed = pcall(TR.place, table_of(), "window/showDocument", params)
      if not ok then
        contain("window/showDocument", placed)
      elseif placed == nil then
        return { success = false }
      else
        params = placed
      end
    end
    if not inner then return nil end
    return inner(err, params, ctx, config)
  end
  own[PUBLISH] = function(err, params, ctx, config)
    local inner = handler_of(PUBLISH)
    if type(params) == "table" and type(params.uri) == "string" then
      local ok, placed = pcall(TR.place, table_of(), PUBLISH, params)
      if not ok then
        contain(PUBLISH, placed)
      elseif placed == nil then
        return nil
      end
    end
    if not inner then return nil end
    return inner(err, params, ctx, config)
  end
  client.handlers = own
end

-- Wrap `client` (once) so that what it answers and says about a notebook lands
-- on the notebook's rows, whichever buffers it is attached to: a client
-- attached only to a .py file next to a notebook is asked about the notebook's
-- cells too. Only the requests of TR.cross and the server messages of
-- install_message_placers are touched. Returns its state, or nil for a client
-- jupynvim runs for itself. A client that is bridged answers through its
-- bridge, which places its answers itself: this wrapper then passes the
-- request on as it is.
function M.install_answers(client)
  if client._jnv_ans then return client._jnv_ans end
  if skipped(client) then return nil end
  local ans = { client = client, bufs = {}, cells = {} }
  client._jnv_ans = ans
  local request = client.request
  client.request = function(self, method, params, handler, bufnr)
    if self._jnv == nil and type(params) == "table" and TR.cross[method] then
      local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
      if inner then handler = place_handler(ans, method, inner) end
    end
    return request(self, method, params, handler, bufnr)
  end
  install_message_placers(client, ans)
  return ans
end

-- Wrap `client` (once). Returns its bridge state, or nil for a client that is
-- not bridged (the plugin's own kernel client gets the refresh step of its
-- answers, install_own). The floats opened from a notebook get their check
-- (keep_floats) once a client is on one.
function M.install(client)
  if client._jnv then return client._jnv end
  keep_floats()
  if skipped(client) then
    if client.name == "jupynvim_kernel" then install_own(client) end
    return nil
  end
  M.install_answers(client)
  -- bufs: buf -> state; fwd and back: the notebook URI <-> the name the
  -- server knows it by (only for a server that reads documents by
  -- extension); back_text: those names (URI and file path) as they appear
  -- inside text, and min_len the length of the shortest of them; cells: the
  -- URI of a cell document -> the state of the notebook it belongs to;
  -- groups: the id of a request sent as several -> the ids of its parts;
  -- twins: the `.R` name of a notebook whose code view is also open under
  -- its own name -> that name, twin_uris: those names, twin_of: that name ->
  -- its `.R` name (see document_ext and walk_back_once)
  local jnv = {
    bufs = {}, fwd = {}, back = {}, back_text = {}, min_len = math.huge, mapped = false, cells = {},
    groups = {}, client = client, twins = {}, twin_uris = {}, twin_of = {},
  }
  client._jnv = jnv
  client.notify = wrap_notify(jnv, client.notify)
  client.request = wrap_request(jnv, client.request)
  wrap_cancel(client, jnv)
  -- a cancelled formatting request closes its format document (lsp/textformat.lua)
  local cancel = client.cancel_request
  client.cancel_request = function(self, id)
    local res = vim.F.pack_len(cancel(self, id))
    local ok, e = pcall(TF().cancelled, self, id)
    if not ok then contain("cancel", e) end
    return vim.F.unpack_len(res)
  end
  wrap_server_messages(client, jnv)
  install_publish(client, jnv)
  install_server_handlers(client, jnv)
  return jnv
end

-- A client detached from a notebook it holds as a notebook is told it is
-- closed, once it is known that no read of the notebook is on its way. Neovim
-- fires LspDetach before it sends the client its didClose (which a server that
-- opens and closes documents is sent): the state is marked detached, and that
-- message is dropped, as the notebook is what the server holds. An unload
-- detaches every client, and a read (:e!) that does not end in a new notebook
-- puts them back (nb._read_clients, M._put_back in init.lua): the server keeps
-- its notebook through such a read, with no didClose and no second didOpen. At
-- the end of the turn a notebook that is being read (nb.reloading, set by the
-- BufReadCmd of the same command) is left open; the end of the read closes it
-- (M.close, when a new notebook replaces it) or resumes it (a client put back).
-- Any other detach (a :bdelete, :LspStop on a client, a detach by hand) closes it.
local function finish_detach(client, jnv, buf, st)
  if not st.detached or st.closed or jnv.bufs[buf] ~= st or client:is_stopped() then return end
  local nb = Notebook.get(buf)
  if nb and nb.reloading then return end
  close_detached(client, jnv, buf, st, "detach")
end

api.nvim_create_autocmd("LspDetach", {
  group = api.nvim_create_augroup("jupynvim.lsp.bridge", { clear = true }),
  callback = function(args)
    local client = args.data and vim.lsp.get_client_by_id(args.data.client_id)
    local jnv = client and client._jnv
    local st = jnv and jnv.bufs[args.buf]
    if not st or st.mode ~= "notebook" or st.closed or client:is_stopped() then return end
    st.detached = true
    local buf = args.buf
    vim.schedule(function() finish_detach(client, jnv, buf, st) end)
  end,
})

-- Called at LspAttach, for a notebook buffer and a client attached to it.
function M.on_attach(buf, client)
  local jnv = M.install(client)
  if not jnv then return end
  local nb = Notebook.get(buf)
  if not nb then return end
  local st = jnv.bufs[buf]
  if st and st.detached and not st.closed then
    -- a client put back on the notebook it still holds (Neovim's didOpen did
    -- it already for a server that opens and closes documents)
    resume(client, jnv, buf, st)
    return
  end
  if not st or st.closed then
    -- A client the bridge did not meet at didOpen (somebody else started it):
    -- it holds the buffer's own rows. One full change puts the code view
    -- there, at the version Neovim is at; a server that reads documents by
    -- extension is told the buffer's document closed and the code view open
    -- under the name it reads; a notebook server is told the document closed
    -- and the notebook open.
    st = track(jnv, buf, M._new_state(client, buf))
    local version = vim.lsp.util.buf_versions[buf] or vim.b[buf].changedtick
    if st.mode == "notebook" then
      open_foreign(client, jnv, buf, st)
    elseif st.mode == "text" and st.server_uri ~= st.uri then
      reopen_as_server_doc(client, jnv, buf, st, version)
    elseif st.mode == "text" and sync_kind(client) ~= 0 then
      client:notify("textDocument/didChange", {
        textDocument = { uri = st.uri, version = version },
        contentChanges = { { text = "" } },
      }, buf)
    end
  end
end

-- The code view of `buf` changed with no change of its text (a cell's type,
-- the kernel's language): every bridged text-mode client gets it, at the
-- version Neovim is at, and every notebook-mode client the cells that are
-- there now.
function M.refresh(buf)
  if not api.nvim_buf_is_valid(buf) or not Notebook.get(buf) then return end
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    local jnv = client._jnv
    local st = jnv and jnv.bufs[buf]
    if st and st.mode == "text" and sync_kind(client) ~= 0 then
      client:notify("textDocument/didChange", {
        textDocument = { uri = st.uri, version = vim.lsp.util.buf_versions[buf] or vim.b[buf].changedtick },
        contentChanges = { { text = "" } },
      }, buf)
    elseif st and st.mode == "notebook" then
      local ok, err = pcall(function()
        if st.closed then
          if not st.closing then
            st = track(jnv, buf, M._new_state(client, buf))
            open_notebook(client, jnv, buf, st)
          end
        else
          NBP.sync(client, jnv, buf, st)
          NBP.remap(client, jnv, buf, st)
        end
      end)
      if not ok then contain("refresh", err) end
    end
  end
end

-- `buf` is going away, or being read again from its file: every notebook-mode
-- client is told its notebook is closed (a client Neovim detaches has been
-- already, by its own didClose). Neovim's didClose that follows is dropped,
-- and its next change opens the notebook afresh.
function M.close(buf)
  for _, client in ipairs(vim.lsp.get_clients()) do
    local jnv = client._jnv
    local st = jnv and jnv.bufs[buf]
    if st and st.mode == "notebook" and not st.closed and not client:is_stopped() then
      close_detached(client, jnv, buf, st, "close")
    end
  end
end

return M
