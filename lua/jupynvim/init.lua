-- jupynvim: VSCode-style Jupyter notebook editing in Neovim.
--
-- Usage (lazy.nvim-style):
--   require("jupynvim").setup({ core_path = "/path/to/jupynvim-core" })
--
-- Or just call setup({}); it'll auto-detect the binary in this repo.

local M = {}

local Notebook = require("jupynvim.notebook")
local Render   = require("jupynvim.notebook.render")
local RPC      = require("jupynvim.rpc")
local Keymaps  = require("jupynvim.notebook.keymaps")
local Image    = require("jupynvim.notebook.image")
local Log      = require("jupynvim.log")

-- The local backend, shared by every local notebook. A remote notebook's
-- backend is M.clients[alias]; per-notebook requests go through
-- M._nb_client(nb) or M._live_client(nb), never through this.
M.client = nil
M.config = {
  core_path = nil,
  -- When jupynvim-core is missing, or older than the plugin because an update
  -- skipped the install hook, download the matching release prebuilt the
  -- first time a notebook opens. false only reports it; :JupynvimInstall
  -- installs by hand.
  auto_install = true,
  python = nil,
  log_level = "info",
  -- "placeholder": real PNG via Kitty Unicode placeholder protocol
  --              (Ghostty 1.3.1+ supports it; image stays anchored to cell)
  -- "kitty":       real PNG via direct placement (lives at fixed screen coords)
  -- "chafa":       ASCII art fallback for terminals without graphics support
  image_renderer = "placeholder",
  -- Inline image grid size in terminal cells (rows x cols). Default 16x48
  -- works for typical matplotlib plots; bump if your terminal is large and
  -- you want sharper output, or shrink for compact display. Affects the
  -- Kitty Unicode placeholder rendering. Reported as #7 by medwatt.
  image_rows = 16,
  image_cols = 48,
  -- Per-action keymap overrides. Each value is a string (replace the lhs), a
  -- table { lhs = ..., mode = ... }, or `false` (disable). See
  -- lua/jupynvim/notebook/keymaps.lua for the full default list. nil/missing
  -- leaves the default in place.
  keymaps = {},
  -- Skip ALL default keybindings if you want to bind everything yourself.
  disable_default_keymaps = false,
  -- Auto-detect a `.venv` (or `venv`, `env`, or Pixi's default env,
  -- `.pixi/envs/default`) next to the notebook or in any parent directory and
  -- use its python as the kernel interpreter. Bypasses needing to
  -- `ipykernel install --user` in every uv/poetry/pdm/pixi project. A Pixi env
  -- is used when there is no venv beside it and ipykernel is installed in it.
  -- Set false to keep the old behavior of using only registered kernelspecs.
  auto_venv = true,
  -- LSP server names that should NOT attach to jupynvim buffers. Empty
  -- by default: users opt in for the ones that misbehave.
  --
  -- Common candidate: `ty` (Astral). It advertises notebookDocumentSync
  -- capability and assumes a `.ipynb` URI's buffer text must be the file's
  -- JSON content. jupynvim's buffer is the rendered cell view, not the
  -- on-disk JSON, so ty emits a "Failed to read notebook" diagnostic on
  -- every notebook open. Add `lsp_blocklist = { "ty" }` to setup if you
  -- hit this and don't need ty on notebooks. The proper long-term fix is
  -- jupynvim implementing the LSP notebook protocol so ty (and future
  -- notebook-aware LSPs) can do per-cell analysis. Tracked for v0.3.
  lsp_blocklist = {},
  -- Named remote profiles for :JupynvimOpenRemote. Each entry maps an alias
  -- (used as `alias:relative/path` in the command) to a connection spec.
  -- Example:
  --   remote = {
  --     mycluster = {
  --       host = "user@cluster.example.edu",
  --       core_path = "~/.local/bin/jupynvim-core",
  --       -- ssh_args = { "-J", "jumpbox" },  -- optional ProxyJump etc
  --       -- slurm = "interact -p GPU-shared --gpus 1 -t 02:00:00", -- v0.3.x
  --     },
  --   }
  remote = {},
  -- Cap how many lines of a cell's output are RENDERED into the buffer. Stored
  -- output is untouched: the .ipynb keeps everything and save is lossless, this
  -- only bounds what treesitter and every other FileType plugin has to parse.
  -- One `!tree` of a dataset directory otherwise puts 24k live lines in the
  -- buffer and costs 2s of frozen UI on open. A longer output shows its first
  -- max_output_lines lines and its last 5, so a training log still shows how
  -- it ended. <leader>nl sets another number for one cell. 0 disables the cap.
  max_output_lines = 500,
  -- The in-process library, libjupynvim, runs heavy work on worker threads
  -- inside Neovim, never on the UI thread. It is optional and everything
  -- works without it. enabled = false never loads it; native = false is the
  -- same. path = "<file>" loads a library you built instead of the one in
  -- core/target/release, next to jupynvim-core; ~ and $VARS in it are
  -- expanded, and a relative path is taken from the current directory when
  -- the library first loads. workers = 0 picks one less than the CPU count,
  -- at least 1 and at most 4; workers = N runs N threads, 1 to 64 (a larger
  -- N runs 64). In the environment, JUPYNVIM_NATIVE=off turns it off and
  -- JUPYNVIM_NATIVE=<file> loads that file, even with enabled = false.
  native = {
    enabled = true,
    path = nil,
    workers = 0,
  },
  -- The colors jupynvim draws with are derived from your colorscheme. A token
  -- set here wins over what the colorscheme gives, for example
  -- palette = { fill = "#1c1f31" }; canvas is the background they are drawn
  -- on, which is otherwise Normal's background or, when Normal has none, the
  -- terminal's own. :JupynvimPalette lists every token and where it came from.
  palette = {},

  -- When an SSH session is active, these keys open the REMOTE tree explorer
  -- instead of the local one; with no active session they fall through to the
  -- local explorer (snacks). Set to {} to disable the hijack and bind
  -- M.explorer / :JupynvimExplorer yourself.
  -- Split to mirror what distros put on these keys locally: <leader>e is the
  -- PROJECT ROOT of the file you are in, <leader>E is the session's base dir.
  -- Both used to open the same place, so the two keys were indistinguishable
  -- once you connected.
  explorer_keys = { "<leader>e" },          -- remote tree at the project root
  explorer_cwd_keys = { "<leader>E" },      -- remote tree at the session home
  -- What counts as a project root when walking up for explorer_keys. A `vcs`
  -- hit wins outright even if a `build` file sits nearer: in a monorepo the
  -- nearest Cargo.toml is a sub-crate, not the project, and distros root on
  -- the repo. `build` is the fallback for code that isn't in version control.
  root_markers = {
    vcs   = { ".git", ".hg", ".svn" },
    build = { "pyproject.toml", "setup.py", "package.json", "Cargo.toml", "go.mod" },
  },
  -- Toggle a remote PTY terminal for the active SSH session (or the local
  -- terminal when not connected). LazyVim's <C-/> is the natural fit; <C-_>
  -- is how many terminals transmit <C-/>. Set to {} to disable + bind yourself.
  terminal_keys = { "<c-/>", "<c-_>" },
  -- Toggle a SECOND remote terminal on the right (open/close like <C-/>),
  -- for a scratch shell to run whatever you like. Set {} to disable.
  terminal_right_keys = { "<leader>tr" },
  -- Remote-terminal resize keys, bound buffer-local on the terminal (they
  -- never shadow your global maps). Two sets:
  --   resize_keys_normal: Shift+hjkl in NORMAL mode.
  --   resize_keys:        Ctrl+arrows in NORMAL + terminal-INSERT mode (so
  --                       you can resize without leaving insert).
  -- Set a field to "" to unbind it.
  terminal = {
    resize_step = 3,
    -- Default sizes (compact; you can resize and it now persists across
    -- toggle). bottom_height = rows for the <C-/> terminal; side_width = cols
    -- for a left/right terminal. nil side_width auto-computes (~40% screen, a
    -- bit narrower). A bottom terminal only resizes height (K/J); a side
    -- terminal only resizes width (H/L) - the other keys are no-ops.
    bottom_height = 9,
    side_width = nil,
    resize_keys_normal = { taller = "K", shorter = "J", broader = "H", narrower = "L" },
    resize_keys = { taller = "<C-Up>", shorter = "<C-Down>", broader = "<C-Left>", narrower = "<C-Right>" },
  },
  -- File-picker / grep keys that should target the REMOTE when SSH-connected
  -- and otherwise replay your own local mapping (captured at bind time, so
  -- LazyVim's local behavior is preserved). Defaults match LazyVim. Set a
  -- group to {} to leave those keys alone.
  pick_keys = {
    files = { "<leader>ff", "<leader><space>" },
    grep  = { "<leader>/", "<leader>sg" },
  },
}

-- Backend spawn, SSH lifecycle and binary deployment live in their own
-- module; install() writes onto M so every entry point is unchanged.
require("jupynvim.backend.connect").install(M)

-- Re-render every visible notebook's frames. Toggling the explorer or a
-- terminal (local snacks float OR remote split) changes the layout, but
-- those toggles settle ASYNC and don't reliably fire a resize event the
-- notebook sees, so the width-sized frames go stale until something else
-- re-renders (the user found `i`/`a` or a second toggle "fixes" it; both
-- just trigger a refresh). So every toggle dispatcher calls this. We fire
-- once on the next tick (synchronous-settle case, before the redraw) and
-- once after a short delay (async-settle backstop). Render.refresh clears
-- and redraws in one pass and re-resolves the notebook's current window,
-- so running it twice never shows a half-state.
function M._refresh_notebooks_soon()
  local Render = require("jupynvim.notebook.render")
  local function each(fn)
    for buf, nb in pairs(Notebook.all()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) ~= -1 then
        fn(nb, vim.fn.bufwinid(buf))
      end
    end
  end
  -- The frame extmarks are already correct after a toggle (verified via
  -- :JupynvimDebugFrames). The real problem is the SCREEN: closing a
  -- terminal float does a PARTIAL repaint that leaves the notebook's cells
  -- stale. The cellmode WinNew/WinClosed handler re-renders + redraws
  -- regardless of how the key was routed; this is a dispatcher-side backstop
  -- for the toggles that DO go through here. No SYNCHRONOUS render: snacks
  -- settles its window async, so an immediate render shows the pre-settle
  -- layout for a tick (the "jump" you saw). Render on the next tick
  -- (settled), then redraw to flush the stale screen. Plain redraw, no flash.
  vim.schedule(function()
    each(function(nb, win) pcall(Render.refresh_sync, nb, win) end)
    pcall(vim.cmd, "redraw")
  end)
  vim.defer_fn(function() pcall(vim.cmd, "redraw") end, 90)
end

-- "~" resolved to an absolute path, learned from the first fs_list that
-- returns it. Rooting at the literal "~" makes the tree show a placeholder
-- row until the listing lands and renames it; once we know the real path we
-- can root there directly and skip that flicker.
-- Session dispatch + the session-only global keys live in their own module;
-- install() writes onto M so every jupynvim.<fn> entry point is unchanged.
require("jupynvim.backend.dispatch").install(M)
--   jupynvim://psc/~/foo.py                →  "psc", "/~/foo.py"  (server expands ~)
function M._parse_uri(uri)
  local alias, path = uri:match("^jupynvim://([^/]+)(/.*)$")
  if alias and path then return alias, path end
  return nil
end

-- A path on a remote, never expanded against this machine. "~/x", "~" and a
-- relative "x" are home-relative and go as "/~/x", which the backend resolves
-- against its own $HOME (arg_path in core/src/rpc/mod.rs), the way the
-- jupynvim:// URIs already name them. An absolute path is kept.
-- "~name/x" is another user's home in the shell and scp. The backend resolves
-- only its own user's "~", so it would read $HOME/~name/x (a file that is not
-- there; :w would create a directory called ~name). That text is refused: it
-- returns nil and a message, and the caller opens nothing. "./~name" is the
-- file of that name in the remote's home.
function M._remote_path(path)
  path = vim.trim(path or "")
  if path:sub(1, 1) == "/" then return path end
  if path == "~" then return "/~" end
  if path:sub(1, 2) == "~/" then return "/" .. path end
  if path:sub(1, 1) == "~" then
    return nil, ("%s is in another user's home, which the remote does not expand; give its absolute path"
      .. " (./%s for a file of that name in the remote's home)"):format(path, path)
  end
  return "/~/" .. path
end

-- One name per file on a remote: its alias plus its absolute path. The
-- explorer and the pickers name a file by the path fs_list gave them
-- (/home/u/x), and _remote_path names "~/x" and a relative "x" by the home
-- ("/~/x"), so one file reached both ways would be two buffers, two sessions
-- and two kernels, and a :w in either would overwrite what the other saved.
-- Whatever names a remote file goes through M._remote_name first, which
-- spells the home out as the backend itself does ($HOME).
-- The home is learned per alias: from the backend's fs_stat of "/~", from
-- the reply to an open of a "/~/x" path, and from the tree's first listing.
-- false is a backend that cannot say (it predates the "path" in fs_stat).
M._remote_homes = {}

function M._note_remote_home(alias, home)
  if not alias or type(home) ~= "string" or home:sub(1, 1) ~= "/" then return end
  if home == "/~" or home:sub(1, 3) == "/~/" then return end
  home = home:gsub("/+$", "")
  M._remote_homes[alias] = home == "" and "/" or home
end

function M._is_home_relative(p)
  return p == "/~" or p:sub(1, 3) == "/~/"
end

-- "/~" and "/~/x" with the home spelled out, once it is known. `p` is a name
-- clean_remote made, so no "/" is repeated in it.
function M._remote_expand(alias, p)
  local home = M._remote_homes[alias]
  if not home then return p end
  if p == "/~" then return home end
  local rest = p:match("^/~/(.+)$")
  if rest then return (home == "/" and "" or home) .. "/" .. rest end
  return p
end

-- The same file spelled with a repeated "/" or a "." step ("~/./x", "a//b")
-- is one name. ".." is left alone: it depends on the remote's symlinks.
local function clean_remote(p)
  local q = p:gsub("/+", "/")
  local prev
  repeat
    prev = q
    q = q:gsub("/%./", "/")
  until q == prev
  q = q:gsub("/%.$", "")
  return q == "" and "/" or q
end

-- What a backend opened "/~/rest" as says where its home is. `asked` is a
-- name M._remote_name made.
local function learn_home_from(alias, asked, named)
  local rest = asked:match("^/~/(.+)$")
  if not rest or type(named) ~= "string" then return end
  if named:sub(-#rest - 1) ~= "/" .. rest then return end
  local home = named:sub(1, #named - #rest - 1)
  M._note_remote_home(alias, home == "" and "/" or home)
end

-- The remote path `p` (as _remote_path made it) under the name its file has
-- on that remote. A home-relative path is spelled out; if the home is not
-- known yet the backend is asked, with `cl` or the alias's own client.
-- A backend that answers without saying is remembered as one that cannot
-- (false). One that does not answer, or answers with an error, is asked
-- again by the next name: it may be starting, or not connected yet. Either
-- way the path is left as it was (the caller can still learn the home from
-- an open's reply), and the error is the second result: "timeout" means the
-- backend had the whole wait a remote request gets, and did not answer.
function M._remote_name(alias, p, cl)
  if not alias then return p end
  p = clean_remote(p)
  if not M._is_home_relative(p) then return p end
  local err
  if M._remote_homes[alias] == nil then
    if not cl then
      local ok, c = pcall(M.client_for, alias)
      cl = ok and c or nil
      if not ok then err = tostring(c) end
    end
    if cl then
      local res
      err, res = cl:call_sync("fs_stat", { path = "/~" }, 30000)
      if not err then
        M._note_remote_home(alias, type(res) == "table" and res.path or nil)
        if M._remote_homes[alias] == nil then M._remote_homes[alias] = false end
      end
    end
  end
  return M._remote_expand(alias, p), err
end

-- Parse a remote-open spec.
--   "alias:relative/or/abs/path"   uses M.config.remote[alias]
--   "user@host:/abs/path"          one-off; alias name defaults to user@host
-- Returns { host, core_path, path, ssh_args, slurm } or nil + err.
function M._parse_remote_spec(s)
  if type(s) ~= "string" or s == "" then return nil, "empty spec" end
  local prefix, path = s:match("^([^:]+):(.+)$")
  if not prefix or not path then return nil, "expected `alias:path` or `user@host:/path`" end
  local profile = M.config.remote and M.config.remote[prefix]
  if profile then
    -- Copy the whole profile so any field (transport_cmd, custom keys) flows
    -- through to use_remote/build_ssh_cmd unchanged.
    local spec = vim.tbl_deep_extend("force", {}, profile)
    spec.host = profile.host or prefix
    spec.path = path
    spec.label = prefix
    return spec
  end
  -- Bare user@host:/path (no configured alias)
  return { host = prefix, path = path, label = prefix }
end

-- Debounced rewrite of cells' output REGIONS (real buffer lines) after
-- kernel events. Bottom-up so line numbers stay valid across edits.
-- opts.keep_clean: the sync changes a view of the notebook, not its text (a
-- widget redraw), so a buffer that was clean stays clean. A queue holds
-- keep_clean only while every request in it asked for that.
local _out_sync = {}  -- buf -> { timer, ids, keep_clean }
function M._queue_output_sync(buf, nb, cell_id, opts)
  local q = _out_sync[buf]
  if not q then q = { ids = {}, keep_clean = true }; _out_sync[buf] = q end
  q.ids[cell_id] = true
  if not (opts and opts.keep_clean) then q.keep_clean = false end
  if q.timer then return end
  q.timer = vim.uv.new_timer()
  q.timer:start(150, 0, vim.schedule_wrap(function()
    if q.timer then q.timer:stop(); q.timer:close(); q.timer = nil end
    local ids, keep = q.ids, q.keep_clean
    q.ids, q.keep_clean = {}, true
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if keep then M._sync_keep_clean(nb, ids) else M._apply_output_sync(nb, ids) end
  end))
end

-- Is an output sync of buf queued and not run yet?
function M._output_sync_pending(buf)
  local q = _out_sync[buf]
  return q ~= nil and q.timer ~= nil
end

function M._apply_output_sync(nb, ids, opts)
  local join = opts and opts.join
  local buf = nb.buf
  local CellMode = require("jupynvim.notebook.cellmode")
  local was_modifiable = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  local ranges = CellMode.ranges(buf)
  -- Outputs streaming in between two of the user's edits share one undo
  -- step. A step per sync pushed the user's own changes out of 'undolevels'
  -- within minutes of a chatty run. After an undo nothing can be joined, and
  -- the write starts a step of its own.
  local before = vim.api.nvim_buf_call(buf, vim.fn.changenr)
  local chained = not join and nb._rewrites and nb._rewrites[before] or false
  vim.api.nvim_buf_call(buf, function()
    CellMode.keep_edit_cursor(buf, function()
      for i = #nb.cells, 1, -1 do
        local cell = nb.cells[i]
        if cell and ids[cell.id] and ranges[i] then
          local r = ranges[i]
          local rep = {}
          if cell.cell_type == "code" then
            local out_lines = Notebook.output_lines(cell)
            if #out_lines > 0 then
              rep = { Notebook.OUT_SEP }
              vim.list_extend(rep, out_lines)
            end
          end
          local s0 = r.out_sep or r.stop
          local e0 = r.out_stop or s0
          if join or chained then pcall(vim.cmd, "undojoin") end
          pcall(vim.api.nvim_buf_set_lines, buf, s0, e0, false, rep)
        end
      end
    end)
  end)
  M._record_boundaries(nb, not join and before or nil, { chained = chained })
  vim.bo[buf].modifiable = not CellMode.is_command(buf) and was_modifiable or false
  if not CellMode.is_command(buf) then vim.bo[buf].modifiable = true end
  Render.refresh(nb, vim.fn.bufwinid(buf))
  -- The cells are built: the tombstones of widgets closed while no cell showed them can
  -- go, unless a queued sync still has cells to build.
  require("jupynvim.notebook.widgets").sweep(nb.session_id, M._output_sync_pending(buf))
end

-- `from` is the backend the event came from (nil when a caller hands one in
-- directly). Only the notebook's own backend speaks for it.
function M._handle_cell_event(p, from)
  if not p or not p.session_id then
    Log.warn("cell_event missing session_id: " .. vim.inspect(p):sub(1, 200))
    return
  end
  Log.debug("cell_event cell=" .. tostring(p.cell_id) .. " kind=" .. tostring(p.event and p.event.kind))
  for buf, nb in pairs(Notebook.all()) do
    if nb.session_id == p.session_id then
      -- Compared with the client registered for its backend, live or not:
      -- the exit callback clears a client's job at once, while its last
      -- events and its on_exit (which unregisters it) are still queued, and
      -- those last events are its own.
      local own
      if nb.alias then own = M.clients[nb.alias] else own = M.client end
      if from and own ~= from then
        Log.warn("cell_event for session " .. tostring(p.session_id) .. " from a backend it does not belong to; dropped")
        return
      end
      local changed = nb:apply_cell_event(p.cell_id, p.event or {})
      -- Output events change cell.outputs but not buffer TEXT, so vim's
      -- "modified" flag stays false. That's why :wqa was a no-op after
      -- running a cell - vim skipped :w because the buffer looked
      -- unchanged. Mark modified so :w / :wqa trigger BufWriteCmd.
      local ek = p.event and p.event.kind
      local touched
      if ek == "execute_input" or ek == "stream" or ek == "execute_result"
         or ek == "display_data" or ek == "error" or ek == "clear_output" then
        touched = { p.cell_id }
      elseif ek == "update_display_data" then
        touched = changed or {}
      end
      if touched and #touched > 0 then
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(buf) then
            vim.bo[buf].modified = true
          end
        end)
        for _, id in ipairs(touched) do M._queue_output_sync(buf, nb, id) end
      end
      -- Images are transmitted by the render the output sync triggers, one
      -- per output. A second, eager transmit here used to write every new
      -- image into the cell's single slot while the render wrote the first
      -- one back, and which plot survived came down to timing (#34).
      vim.schedule(function()
        Render.refresh(nb, vim.fn.bufwinid(buf))
      end)
      return
    end
  end
  Log.warn("no buf for session " .. tostring(p.session_id))
end

-- ---------- buffer lifecycle ----------

M._opening = M._opening or {}
-- the backend of each open M._opening holds: its alias, false for local
M._opening_from = M._opening_from or {}
-- abs -> true while that open waits on its reply: it reads no buffer then,
-- so a read of the name in that time is another open (an :edit, a plugin)
M._asking = M._asking or {}

-- Walk up from `start_dir` looking for a project python. Each directory is
-- checked for a venv under `.venv`, `venv` and `env` (`Scripts\python.exe` on
-- Windows) and then for Pixi's default environment, `.pixi/envs/default`
-- (`python.exe` at the env root on Windows, where Pixi puts it). The first
-- interpreter found decides: return its path if ipykernel is importable from
-- it, nil if not (an outer env is not tried instead).
local function find_local_venv_python(start_dir)
  local is_win = package.config:sub(1, 1) == "\\"
  local bin = is_win and "Scripts\\python.exe" or "bin/python"
  local pixi_bin = is_win and "python.exe" or "bin/python"
  local dir = start_dir
  for _ = 1, 10 do
    for _, name in ipairs({ ".venv", "venv", "env" }) do
      local candidate = dir .. "/" .. name .. "/" .. bin
      if vim.fn.executable(candidate) == 1 then
        vim.fn.system({ candidate, "-c", "import ipykernel" })
        if vim.v.shell_error == 0 then return candidate end
        return nil  -- venv exists but no ipykernel - don't fall back silently
      end
    end
    -- Pixi's default environment, after the venvs of the same directory.
    local pixi_candidate = dir .. "/.pixi/envs/default/" .. pixi_bin
    if vim.fn.executable(pixi_candidate) == 1 then
      vim.fn.system({ pixi_candidate, "-c", "import ipykernel" })
      if vim.v.shell_error == 0 then return pixi_candidate end
      return nil  -- a Pixi env exists but no ipykernel: nothing is installed into it
    end
    local parent = vim.fn.fnamemodify(dir, ":h")
    if parent == dir then break end
    dir = parent
  end
  return nil
end
M._find_local_venv_python = find_local_venv_python

-- The kernel's language as a Neovim filetype. Only a notebook with no
-- language metadata at all is assumed to be Python. Any other unknown
-- language used to become "python" too, and pyright attached to it.
local KNOWN_FT = { python = "python", julia = "julia", r = "r", javascript = "javascript",
                   typescript = "typescript", bash = "sh", sh = "sh", zsh = "zsh" }
-- Names that mean "no language yet": VSCode saves a notebook with no kernel
-- picked as plaintext.
local NO_LANG = { [""] = true, plaintext = true, text = true }
local function language_filetype(snap)
  local meta = snap.metadata or {}
  local info = meta.language_info or {}
  local function norm(v)
    if type(v) ~= "string" then return nil end
    v = vim.trim(v):lower()
    if NO_LANG[v] then return nil end
    -- "python3", "Python 3", "ipython" are all Python
    if v:match("^i?python%s*%d*[%.%d]*$") then return "python" end
    return v
  end
  local lang = norm((meta.kernelspec or {}).language) or norm(info.name)
  if not lang then return "python" end
  if KNOWN_FT[lang] then return KNOWN_FT[lang] end
  local ext = info.file_extension
  if type(ext) == "string" and ext ~= "" then
    local ft = vim.filetype.match({ filename = "cell" .. ext })
    if ft then return ft end
  end
  lang = lang:gsub("[^%w_.-]", "")
  return lang ~= "" and lang or "text"
end
M._language_filetype = language_filetype

local function where(alias) return alias and ("from " .. alias) or "locally" end

-- One buffer per name: a notebook another backend has, or is opening, under
-- this name is refused, never taken over or dropped without a word.
local function refuse_other_backend(abs, held_by, alias)
  vim.notify(("jupynvim: %s is already open %s. Close it with :bwipeout before opening it %s.")
    :format(abs, where(held_by), where(alias)), vim.log.levels.ERROR)
end

-- An open of `abs` waits on its reply, and call_sync's wait runs other code
-- (a timer, an autocommand, a second click). A second open of the name from
-- the same backend is that same open; one from another backend is refused.
local function opening_elsewhere(abs, alias)
  local held = M._opening_from[abs]
  if held == nil or (held or nil) == alias then return end
  refuse_other_backend(abs, held or nil, alias)
end

local function start_opening(abs, alias)
  M._opening[abs] = true
  M._opening_from[abs] = alias or false
end

local function done_opening(abs)
  M._opening[abs] = nil
  M._opening_from[abs] = nil
  M._asking[abs] = nil
end

function M.open(path, opts)
  opts = opts or {}
  -- The notebook's backend is fixed by opts.alias alone: a remote alias for a
  -- notebook on that remote (the explorer, the pickers, the URI handler and
  -- :JupynvimOpenRemote pass it), none for a local one. A local open never
  -- follows whichever remote was used last.
  local alias = opts.alias
  if alias == "" or alias == "local" then alias = nil end
  -- A remote path is the remote's own, never expanded here.
  local abs, path_err
  -- the backend, when the name needs it (a home not learned yet)
  local cl
  if alias then
    abs, path_err = M._remote_path(path)
    if not abs then
      vim.notify("jupynvim: " .. path_err, vim.log.levels.ERROR)
      return nil
    end
    -- One name per file: a home-relative path is spelled out as the backend
    -- spells it, so the lookup below meets the explorer's absolute name
    if M._is_home_relative(abs) and M._remote_homes[alias] == nil then
      local okc, c = pcall(M.client_for, alias)
      if not okc then
        vim.notify(tostring(c), vim.log.levels.ERROR)
        return nil
      end
      cl = c
    end
    local name_err
    abs, name_err = M._remote_name(alias, abs, cl)
    -- The backend did not answer the home lookup in the whole wait a remote
    -- open gets (a remote still starting, a link that hangs). The open would
    -- wait as long again: one open waits once.
    if name_err == "timeout" then
      vim.notify("jupynvim open failed: timeout", vim.log.levels.ERROR)
      return nil
    end
  else
    abs = vim.fn.fnamemodify(path, ":p")
  end
  -- Clear stray direct placements left by file explorers (snacks.image
  -- previews .ipynb files and the placement survives past the explorer
  -- closing, overlaying our cell renders at the wrong size). We only
  -- clear visible placements, not image data, so kitty auto-re-creates
  -- our virtual placements from the buffer's placeholder chars on the
  -- next redraw and the gif animation isn't disturbed.
  pcall(function() Image.clear_visible_placements() end)

  -- Idempotency #1: if a notebook for this path is already alive AND we're not
  -- being asked to force-reload, just refocus and re-render.
  -- Only a buffer of exactly this file. bufnr(abs) reads abs as a file
  -- pattern: it also takes a name this path is merely part of (a local
  -- x/home/u/R.ipynb for a remote /home/u/R.ipynb) and, with [ * ? { } in
  -- the path, another file's name (run[1]/R.ipynb for run1/R.ipynb).
  -- bufexists() matches a whole name, never part of one or a pattern, and
  -- bufadd() then hands back that very buffer: it never creates one for a
  -- name that exists. Both also take the buffer of the same file on this
  -- machine under another name (through a symlink, and on macOS a name that
  -- differs only by case), as Neovim does for every local file.
  local existing_buf = vim.fn.bufexists(abs) == 1 and vim.fn.bufadd(abs) or -1
  local force = opts.force
  if existing_buf > 0 then
    local existing_nb = Notebook.get(existing_buf)
    -- One buffer per name: a notebook another backend has open under this
    -- name is refused rather than taken over. One :bdelete closed is
    -- replaced, its session closed on its own backend below. That is only
    -- this call: the buffer keeps its notebook and the backend it came from,
    -- so a later :edit of the name brings that notebook back. :bwipeout drops
    -- both, and frees the name for every way of opening it.
    if existing_nb and existing_nb.alias ~= alias then
      if vim.fn.buflisted(existing_buf) == 1 then
        refuse_other_backend(abs, existing_nb.alias, alias)
        return nil
      end
      force = true
    end
    -- Closed with :bdelete on this same backend: the buffer is unloaded, and
    -- showing it would read it through the *.ipynb BufReadCmd, which takes
    -- the read for an :edit of the path. It is read again here, as that
    -- read would: the old session closed, a new one opened on this backend.
    if existing_nb and not force and not vim.api.nvim_buf_is_loaded(existing_buf) then
      force = true
    end
    if existing_nb and not force then
      -- Already open: if a window already shows it, FOCUS that window (like
      -- <C-w>w to it) rather than re-displaying the buffer in the current
      -- window. Re-displaying (e.g. when the explorer opens the same file)
      -- duplicated the notebook into the explorer's pane and forced a stale
      -- re-render. Only fall back to set_current_buf when no window shows it.
      local wins = vim.fn.win_findbuf(existing_buf)
      if #wins > 0 then
        pcall(vim.api.nvim_set_current_win, wins[1])
      else
        vim.api.nvim_set_current_buf(existing_buf)
      end
      Render.refresh(existing_nb, vim.fn.bufwinid(existing_buf))
      return existing_buf
    end
  end

  -- Idempotency #2: re-entrancy guard. The first M.open is mid-flight
  -- (likely blocked in call_sync's vim.wait). A second BufReadCmd that fires
  -- during the wait must NOT touch the notebook the first call is building
  -- (including the force-tear-down path below, which would wipe the new nb
  -- before the outer call finishes).
  -- One from another backend is refused, and says so.
  if M._opening[abs] then
    opening_elsewhere(abs, alias)
    return existing_buf > 0 and existing_buf or nil
  end
  start_opening(abs, alias)

  -- Resolved only now, so a refocus or a refused open spawns nothing. A
  -- missing backend is a setup problem with a fix to point at, not a stack
  -- trace out of a scheduled callback.
  if not cl then
    local ok, c
    if alias then ok, c = pcall(M.client_for, alias) else ok, c = pcall(M._ensure_client) end
    if not ok then
      done_opening(abs)
      vim.notify(tostring(c), vim.log.levels.ERROR)
      return
    end
    cl = c
  end

  -- Force reload: tear down old session BEFORE creating new one. Safe to do
  -- now that the re-entrancy guard is set. The old session is closed on the
  -- backend that holds it.
  if existing_buf > 0 then
    local existing_nb = Notebook.get(existing_buf)
    if existing_nb and force then
      local old = M._live_client(existing_nb)
      if old then old:call("close", { session_id = existing_nb.session_id }, function() end) end
      Notebook.remove(existing_buf)
      pcall(function() require("jupynvim.notebook.image").clear_all() end)
      -- A notebook-aware server (ty) still holds the old document, and on
      -- reopen the same client re-attaches, which is taken as already open,
      -- so it never saw the notebook as read again. Close it so the attach
      -- that follows sends a fresh didOpen.
      pcall(function() require("jupynvim.lsp.notebook").on_close(existing_buf) end)
    end
  end

  -- Remote backends (SSH-spawned) take longer to first-respond because of
  -- ssh connect + scheduler attach (srun, etc) + binary startup. Bump to 30s
  -- so a slow PSC node doesn't time out before jupynvim-core is ready.
  local open_timeout = alias and 30000 or 5000
  M._asking[abs] = true
  local err, result = cl:call_sync("open", { path = abs }, open_timeout)
  M._asking[abs] = nil
  if err then
    done_opening(abs)
    vim.notify("jupynvim open failed: " .. tostring(err), vim.log.levels.ERROR)
    return
  end
  local sid = result.session_id
  local snap = result.snapshot

  -- A backend that could not tell its home (one that predates the path in
  -- fs_stat) still names the file it opened: the file is known by that name.
  -- Another buffer may hold it already, opened by its absolute name, or an
  -- open by that name may be waiting on its own reply (this one ran inside
  -- that wait). Either way this session is one too many: it is closed here,
  -- before anything starts a kernel for it. A waiting open from another
  -- backend is said, as an open notebook of another backend is.
  if alias and M._is_home_relative(abs) and type(snap) == "table" and type(snap.path) == "string"
      and snap.path:sub(1, 1) == "/" and snap.path ~= abs then
    learn_home_from(alias, abs, snap.path)
    done_opening(abs)
    abs = snap.path
    local eb = vim.fn.bufexists(abs) == 1 and vim.fn.bufadd(abs) or -1
    if M._opening[abs] then
      cl:call("close", { session_id = sid }, function() end)
      opening_elsewhere(abs, alias)
      return eb > 0 and eb or nil
    end
    if eb > 0 and Notebook.get(eb) then
      cl:call("close", { session_id = sid }, function() end)
      return M.open(abs, opts)
    end
    start_opening(abs, alias)
  end

  -- Create or reuse the buffer of exactly this file (bufadd never takes a
  -- name this path is only part of or matches as a pattern, which
  -- bufnr(abs, true) did)
  local buf = vim.fn.bufadd(abs)
  vim.api.nvim_buf_set_name(buf, abs)
  -- acwrite forces :w through our BufWriteCmd. With "" Neovim sometimes
  -- falls through to native write that dumps the visible cell-rendered
  -- text to disk, breaking save. Neovim's vim.lsp.enable callback
  -- explicitly skips buftype != '' (runtime/lua/vim/lsp.lua: lsp_enable_callback)
  -- so we attach LSP manually below in M._attach_lsp.
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  -- List it so it shows in the bufferline as a tab, like the .py/.rs files the
  -- explorer opens via :edit (bufadd creates it UNLISTED otherwise).
  vim.bo[buf].buflisted = true
  local ft = language_filetype(snap)
  vim.b[buf].jupynvim_filetype = ft

  local nb = Notebook.create(buf, abs, sid, snap)
  -- before anything can send a request for it
  nb.alias = alias
  vim.b[buf].jupynvim_alias = alias
  nb.notebook_meta = { language = ft }
  -- the undo file read back below holds outputs as the last save showed them
  local uf = vim.api.nvim_buf_call(buf, function() return vim.fn.undofile(abs) end)
  M._restore_views(nb, uf)
  M._populate_buffer(nb)
  -- Snapshot the rendered buffer text as the "saved" baseline. TextChanged
  -- compares against this to decide whether to force modified=true. Without
  -- a baseline, an open with no edits would still flip modified on the
  -- first internal repaint that fires TextChanged.
  nb.saved_hash = vim.fn.sha256(
    table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  -- Wipe undo history. BufReadCmd pre-populates the buffer with one empty
  -- placeholder line per on-disk json line so plugins like snacks picker
  -- can call nvim_win_set_cursor without "Cursor position outside buffer"
  -- errors. _populate_buffer then replaces those placeholders with the
  -- rendered cells. Both writes land in the undo history, so a fresh `u`
  -- after open jumps back to a buffer of N empty lines under one giant
  -- "Markdown" cell. Clearing undolevels (then restoring) discards the
  -- pre-edit history without affecting future edits.
  do
    local prev = vim.bo[buf].undolevels
    -- Force modifiable for the no-op insert: after :bd + reopen the reused
    -- buffer can come back with 'modifiable' off (cellmode leaves it off in
    -- command mode), which made this normal! a<BS> throw E21.
    local prev_mod = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    vim.bo[buf].undolevels = -1
    vim.api.nvim_buf_call(buf, function()
      vim.cmd('exe "normal! a \\<BS>\\<Esc>"')
    end)
    vim.bo[buf].undolevels = prev
    vim.bo[buf].modifiable = prev_mod
    -- The no-op insert/backspace bumps `modified` even though buffer text is
    -- unchanged. Reset it so :q doesn't prompt to save on a freshly-opened
    -- file the user hasn't actually edited.
    vim.bo[buf].modified = false
  end
  -- Enable persistent undo so `u` works across nvim sessions. The undo file
  -- is keyed by the .ipynb absolute path; cell ids in the file are stable
  -- across opens, so replaying undo entries through replace_cells matches
  -- cells correctly. Vim's normal-load path auto-reads the undo file, but
  -- our BufReadCmd hijack bypasses that, so we rundo manually here.
  vim.bo[buf].undofile = true
  vim.api.nvim_buf_call(buf, function()
    if uf ~= "" and vim.fn.filereadable(uf) == 1 then
      pcall(vim.cmd, "silent! rundo " .. vim.fn.fnameescape(uf))
    end
  end)
  -- the cell guard's undo numbers from the populate above named states the
  -- wipe and the rundo replaced
  M._start_history(nb, uf)
  M._attach_autocmds(buf)
  Keymaps.attach(buf, M)
  require("jupynvim.notebook.cellmode").attach(buf, M)

  -- Display the buffer FIRST so we have a real window for the synchronous
  -- option-setting that follows. Without this, win_findbuf is empty and
  -- conceallevel doesn't get applied before the first redraw - which made
  -- the literal "# %%[jupynvim:cell-sep]" markers flash visible on open.
  vim.api.nvim_set_current_buf(buf)
  local cur_win = vim.api.nvim_get_current_win()
  M._disable_indent_guides(buf)

  -- Force a single window for the notebook buffer. Other plugins (LazyVim
  -- defaults, snacks.dashboard, neo-tree, etc.) sometimes auto-split on
  -- :edit, which makes cells appear duplicated.
  local wins = vim.fn.win_findbuf(buf)
  if #wins > 1 then
    for _, w in ipairs(wins) do
      if w ~= cur_win then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
  end

  -- Window options NOW (synchronously, while the buffer is displayed) so
  -- the conceal extmarks placed by _populate_buffer take effect on the
  -- very first redraw. Doing this in a scheduled callback caused a one-frame
  -- flash where the separator markers were visible.
  vim.api.nvim_win_call(cur_win, function()
    -- nolist: a global `set list` (LazyVim sets it) renders the trailing
    -- spaces on blank output lines (the "  " from OUT_INDENT) as listchars
    -- `trail` dashes, which showed as stray gray marks between output blocks.
    -- A rendered notebook view shouldn't show whitespace markers anyway.
    -- nocursorline: notebooks open in command mode where the cursor is hidden;
    -- cursorline would paint the parked cursor's line and fight the per-cell
    -- orange anchor. cellmode turns it back on for edit mode (active-line
    -- highlight, like VSCode) and off again on Esc back to command.
    vim.cmd("setlocal nolist nocursorline signcolumn=no conceallevel=2 concealcursor=nc wrap linebreak breakindent breakindentopt=min:2 nofoldenable foldmethod=manual")
    vim.cmd([[setlocal showbreak=\ ]])
  end)
  -- Cursor to top of the rendered notebook. The BufReadCmd pre-populates
  -- the buffer with one placeholder line per on-disk json line so plugins
  -- like snacks picker can call nvim_win_set_cursor without "outside
  -- buffer" errors. After _populate_buffer replaces those placeholders
  -- with the shorter rendered content, the cursor would otherwise be
  -- stuck at a high line number and clamped to the last line, leaving
  -- the view scrolled down. Anchor at (1, 0) so we at least land on the
  -- first source line. The cell header `virt_lines_above` of line 1 is
  -- a known limitation - clipped above the window's top edge until the
  -- user scrolls up. Acceptable trade-off vs. a phantom-line refactor.
  pcall(vim.api.nvim_win_set_cursor, cur_win, { 1, 0 })
  -- Restore where the cursor last sat (each cell's remembered line + the active
  -- position) from the sidecar, so reopening lands you where you left off.
  pcall(M._restore_cursor_positions, nb, buf, cur_win)

  -- Set filetype AFTER buffer display + window setup so FileType-driven
  -- plugins (treesitter, snippets, copilot) see a fully-prepared buffer.
  -- Setting `filetype` fires FileType, which in turn loads ftplugin/indent
  -- via Neovim's runtime autocmds. For buffers created via nvim_buf_set_lines
  -- (instead of `:edit`) the indent file occasionally doesn't get sourced;
  -- explicitly source it so `for i in range(...):<CR>` auto-indents.
  vim.bo[buf].filetype = ft
  vim.api.nvim_win_call(cur_win, function()
    pcall(vim.cmd, "runtime! ftplugin/" .. ft .. ".vim")
    pcall(vim.cmd, "runtime! ftplugin/" .. ft .. "/*.vim")
    pcall(vim.cmd, "runtime! indent/" .. ft .. ".vim")
    -- nvim-treesitter binds indentexpr to nvim_treesitter#indent() during
    -- FileType. That function consults the parse tree, which we
    -- periodically invalidate via set_included_regions, so Enter after `:`
    -- sometimes drops the indent until the tree re-parses. The runtime
    -- indent file's python#GetIndent is regex-based and doesn't depend on
    -- treesitter state, so re-asserting it here gives consistent autoindent.
    if ft == "python" then
      pcall(function() vim.bo[buf].indentexpr = "python#GetIndent(v:lnum)" end)
    end
  end)
  -- Re-scope treesitter NOW. _populate_buffer already called this, but that
  -- ran before the filetype above attached the parser, so it was a no-op and
  -- treesitter would parse the whole buffer (markdown + separators + code)
  -- unscoped, which throws the Python parser into error recovery and the
  -- cells render plain. Re-run it here, after the parser exists, so code
  -- cells are highlighted even if no edit (which also re-syncs) ever happens.
  pcall(M._sync_treesitter_ranges, nb)

  -- Look up the kernel python BEFORE LSP attaches so we can inject
  -- settings.python.pythonPath + analysis.extraPaths into the config.
  -- basedpyright doesn't execute the interpreter to discover sys.path - it
  -- probes the filesystem under <pythonPath>/../lib/.../site-packages. With
  -- Homebrew Python that path is empty (numpy actually lives at
  -- /opt/homebrew/lib/python3.14/site-packages). We run the kernel python
  -- once to harvest its real site-packages directories.
  local py_path
  local extra_paths = {}
  local is_remote = alias ~= nil
  -- Local-only: .venv discovery walks the local filesystem and the python
  -- introspection runs locally. For remote notebooks the kernel lives on the
  -- remote backend; the LSP work that wants sys.path won't make sense anyway
  -- until we implement Phase 6 (remote LSP relay). Skip both for now.
  -- Python notebooks only. For any other kernel argv[1] is its own runtime,
  -- and probing it with `-c "import sys"` handed a julia binary to pyright
  -- as the python path.
  if not is_remote and ft == "python" then
    if M.config.auto_venv ~= false then
      local nb_dir = vim.fn.fnamemodify(abs, ":h")
      py_path = find_local_venv_python(nb_dir)
    end
    if not py_path then
      local kspec_name = (snap.metadata and snap.metadata.kernelspec and snap.metadata.kernelspec.name) or "python3"
      local kerr, kres = cl:call_sync("list_kernels", {}, 2000)
      if not kerr and type(kres) == "table" then
        for _, k in ipairs(kres) do
          if k.name == kspec_name and k.argv and k.argv[1] then
            py_path = k.argv[1]
            break
          end
        end
      end
    end
    -- Belt-and-braces: even when is_remote is false, refuse to spawn a
    -- python that isn't executable here. A stale local kernelspec pointing
    -- at a remote-only path (PSC anaconda etc) was producing E475.
    if py_path and vim.fn.executable(py_path) == 1 then
      local sys_path = vim.fn.system({ py_path, "-c", "import sys; print('\\n'.join(p for p in sys.path if p))" })
      if vim.v.shell_error == 0 then
        for line in sys_path:gmatch("[^\r\n]+") do
          if line:find("site%-packages") or line:find("dist%-packages") then
            table.insert(extra_paths, line)
          end
        end
      end
    elseif py_path then
      Log.warn("kernel python path '" .. py_path .. "' is not executable locally; skipping sys.path probe")
      py_path = nil
    end
  end
  nb.kernel_python_path = py_path
  nb.kernel_extra_paths = extra_paths
  M._attach_lsp(buf, ft, py_path, extra_paths)
  -- Kernel-backed completion + hover via virtual LSP. Language-agnostic:
  -- the kernel's complete_request/inspect_request handle the actual work,
  -- so the same code path serves Python, Julia, R, anything with a kernel.
  -- Asked of the notebook's own backend, and only while it runs.
  pcall(function()
    require("jupynvim.lsp.kernel").attach(buf,
      function() return Notebook.get(buf) end,
      function() return M._live_client(Notebook.get(buf)) end)
  end)

  Render.refresh(nb, cur_win)
  done_opening(abs)

  -- Fast follow-up render + redraw. The first paint can be incomplete if the
  -- user fires a command the instant the notebook opens (e.g. run-all), so
  -- the frames look absent for a beat; this repaints once things settle. (It
  -- does not speed up treesitter's own async parse, which colors a little
  -- later on its own.)
  vim.defer_fn(function()
    if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) ~= -1 then
      pcall(M._sync_treesitter_ranges, nb)  -- backstop if the parser wasn't ready synchronously
      pcall(Render.refresh, nb, vim.fn.bufwinid(buf))
      pcall(vim.cmd, "redraw")
    end
  end, 120)

  -- Treesitter scoping can be reset asynchronously after open by an LSP
  -- attaching or the kernel starting (the "leader-nB too fast renders plain"
  -- path: running cells starts the kernel, which makes the LSP attach). We
  -- re-scope in those handlers, but the exact moment the reset lands is
  -- timing-dependent, so also run a couple of self-healing passes over the
  -- first second. _sync compares actual-vs-desired regions, so each pass is a
  -- cheap no-op (a row-signature compare, no re-parse) once scoping is correct.
  for _, delay in ipairs({ 400, 1000 }) do
    vim.defer_fn(function()
      if vim.api.nvim_buf_is_valid(buf) then pcall(M._sync_treesitter_ranges, nb) end
    end, delay)
  end

  -- Auto-start kernel based on notebook metadata
  vim.defer_fn(function() M.start_kernel(buf) end, 50)
  return buf
end

-- Attach LSP clients manually. Two problems we work around here:
--
-- 1. Many LazyVim-style configs lazy-load nvim-lspconfig / mason-lspconfig on
--    `BufReadPre, BufNewFile`. But .ipynb opens go through our `BufReadCmd`
--    hijack, and Vim's "Cmd" events SUPPRESS BufReadPre, so the LSP plugin
--    never loads → vim.lsp._enabled_configs stays empty. We force-load it
--    via lazy.nvim's API.
--
-- 2. Even with configs registered, Neovim's own FileType callback for
--    vim.lsp.enable bails on `buftype ~= ''` (runtime/lua/vim/lsp.lua,
--    lsp_enable_callback). We need buftype='acwrite' for save hijack, so
--    we replicate the callback body (filetype filter + vim.lsp.start) but
--    skip the buftype guard.
function M._attach_lsp(buf, ft, py_path, extra_paths)
  -- Force-load any LSP plugins gated on BufReadPre that our BufReadCmd skipped.
  -- Only attempt plugins lazy.nvim actually knows about. Without the per-name
  -- check, lazy.load emits "Plugin X not found" notifications for users who
  -- don't have nvim-lspconfig / mason installed. (Reported in #6 by medwatt.)
  pcall(function()
    local ok_lazy, lazy = pcall(require, "lazy")
    if not ok_lazy then return end
    local known = require("lazy.core.config").plugins or {}
    local to_load = {}
    for _, name in ipairs({ "nvim-lspconfig", "mason-lspconfig.nvim", "mason.nvim" }) do
      if known[name] then table.insert(to_load, name) end
    end
    if #to_load > 0 then lazy.load({ plugins = to_load }) end
  end)
  -- Some setups also register configs by firing BufReadPre at FileType time.
  pcall(vim.api.nvim_exec_autocmds, "BufReadPre", { buffer = buf, modeline = false })

  local lsp = vim.lsp
  if not (lsp and lsp.config and lsp._enabled_configs) then
    pcall(vim.cmd, "LspStart")
    return
  end
  if not next(lsp._enabled_configs) then
    -- No configs registered yet; try once more after a short defer in case
    -- mason-lspconfig is still finishing its async registry refresh.
    vim.defer_fn(function()
      if vim.api.nvim_buf_is_valid(buf) then M._attach_lsp(buf, ft, py_path, extra_paths) end
    end, 200)
    return
  end
  -- LSP servers the user blocked from attaching to jupynvim buffers. ty,
  -- for example, treats `.ipynb` URIs as raw notebooks and emits a
  -- "Failed to read notebook ... isn't valid JSON" diagnostic on every
  -- buffer because our rendered cell view isn't JSON.
  local blocklist = {}
  for _, n in ipairs(M.config.lsp_blocklist or {}) do blocklist[n] = true end
  for name in pairs(lsp._enabled_configs) do
    if blocklist[name] then goto continue end
    local config = lsp.config[name]
    local ft_ok = config
      and (not config.filetypes or vim.tbl_contains(config.filetypes, ft))
    if ft_ok then
      local cfg = vim.deepcopy(config)
      -- Force Full sync ONLY for Python LSPs. The cleaned-text patch in
      -- jupynvim.lsp's _buf_get_full_text only blanks markdown for Python
      -- (basedpyright would otherwise parse markdown as code), and Full
      -- sync routes didChange through that patch. For Julia/R/etc. there's
      -- no cleaning to apply, and forcing Full sync can destabilise some
      -- servers (julials dies on startup with Full sync). Default to
      -- whatever sync the server announces.
      if name == "basedpyright" or name == "pyright" or name == "pylsp" or name == "ruff" then
        require("jupynvim.lsp").force_full_sync(cfg)
      end
      -- Inject the kernel's interpreter AND its real site-packages dirs.
      -- pythonPath alone is not enough for basedpyright because it probes
      -- <pythonPath>/../lib for site-packages instead of running the
      -- interpreter, and Homebrew Python's site-packages live elsewhere.
      if py_path and py_path ~= ""
         and (name == "basedpyright" or name == "pyright" or name == "pylsp" or name == "ruff") then
        cfg.settings = vim.tbl_deep_extend("force", cfg.settings or {}, {
          python = { pythonPath = py_path, analysis = { extraPaths = extra_paths or {} } },
          basedpyright = {
            python = { pythonPath = py_path },
            analysis = { extraPaths = extra_paths or {} },
          },
        })
        cfg.init_options = vim.tbl_deep_extend("force", cfg.init_options or {}, {
          settings = {
            python = { pythonPath = py_path },
            basedpyright = { analysis = { extraPaths = extra_paths or {} } },
          },
        })
      end
      -- For Mason's julials wrapper: the wrapper script hard-fails with
      -- "Usage: julia-lsp <julia-env-path>" when launched without an env
      -- path. nvim-lspconfig + mason-lspconfig set this via a before_init
      -- hook, but in our manual vim.lsp.start path before_init's mutation
      -- of cfg.cmd doesn't always reach the process spawn. Resolve the env
      -- path ourselves and set cfg.cmd directly so the spawn always sees it.
      if name == "julials" then
        if not cfg.julia_env_path then
          local home = vim.env.HOME or os.getenv("HOME")
          if home then
            local guess = home .. "/.julia/environments"
            local entries = vim.fn.glob(guess .. "/v*", true, true)
            table.sort(entries, function(a, b) return a > b end)  -- newest first
            if entries[1] and vim.fn.isdirectory(entries[1]) == 1 then
              cfg.julia_env_path = entries[1]
            end
          end
        end
        if cfg.julia_env_path then
          cfg.cmd = { "julia-lsp", vim.fn.expand(cfg.julia_env_path) }
        end
      end
      local python_server = name == "basedpyright" or name == "pyright" or name == "pylsp" or name == "ruff"
      local opts = {
        bufnr = buf,
        -- Don't reuse a client started for a different interpreter, or its
        -- settings.python.pythonPath would not apply. One started for this
        -- interpreter and root is fine to reuse. Refusing every client made
        -- each reopen of a notebook start another pyright and leave the old
        -- one running with no buffer.
        reuse_client = (py_path or python_server) and function(client, conf)
          if client:is_stopped() or client.name ~= conf.name
             or client.config.root_dir ~= conf.root_dir then
            return false
          end
          if not python_server then return true end
          -- It must sync in full, as force_full_sync set it up above: the
          -- cleaned text in jupynvim.lsp only reaches the server that way.
          -- One vim.lsp.enable started for a .py file syncs incrementally,
          -- and taking it over sent the notebook's raw markdown and output
          -- lines to the server.
          if (client.flags or {}).allow_incremental_sync ~= false then return false end
          -- A Python server is pointed at ONE notebook's kernel for every
          -- buffer it serves (_sync_lsp_python_path), so one another notebook
          -- is using is not shared: switching that notebook's kernel would
          -- move this one's imports too. One no buffer uses, left behind by
          -- :bdelete, is reused whatever its interpreter; LspAttach points
          -- it at this notebook's. Refusing those made every reopen start
          -- another server and leave the old one running.
          for b in pairs(client.attached_buffers or {}) do
            if b ~= buf then return false end
          end
          return true
        end or cfg.reuse_client,
        _root_markers = cfg.root_markers,
      }
      -- Fallback root_dir for servers whose strict root_markers don't match.
      -- Mason's julia-lsp wrapper hard-fails without an env-path argument
      -- (which nvim-lspconfig builds from root_dir), so we'd see "Client
      -- julials quit with exit code 1" for any notebook outside a Julia
      -- project. Use the buffer's directory as a last resort so the LSP
      -- always has SOME root to work with. Only applies if the config didn't
      -- already specify a root_dir.
      local function resolve_root(root_dir)
        if not root_dir or root_dir == "" then
          local bufpath = vim.api.nvim_buf_get_name(buf)
          if bufpath ~= "" then
            root_dir = vim.fs.dirname(bufpath)
          end
        end
        return root_dir
      end
      local function start_with_log()
        local ok, res = pcall(lsp.start, cfg, opts)
        if not ok then
          vim.schedule(function()
            vim.notify(("jupynvim LSP %s: %s"):format(name, tostring(res)),
              vim.log.levels.WARN)
          end)
        end
      end
      if type(cfg.root_dir) == "function" then
        cfg.root_dir(buf, function(root_dir)
          cfg.root_dir = resolve_root(root_dir)
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(buf) then start_with_log() end
          end)
        end)
      else
        if not cfg.root_dir and cfg.root_markers then
          local found = vim.fs.root(buf, cfg.root_markers)
          cfg.root_dir = resolve_root(found)
        elseif not cfg.root_dir then
          cfg.root_dir = resolve_root(nil)
        end
        start_with_log()
      end
    end
    ::continue::
  end
end

-- ---------- cell boundaries ----------
--
-- Cells, their outputs and the boundaries between them are all real buffer
-- lines, so ordinary editing can break a boundary. <BS> at the start of a
-- cell joined its first line onto the separator above, and J or <Del> at a
-- cell's end joined the one below. dj, dG or d} from a cell's last line
-- deleted one outright. sync_from_buffer pairs cells with the text between
-- separators by position, so the next :w put a cell's code under its
-- neighbor's id, or dropped it. One keystroke lost a cell.
--
-- The last good state is remembered: its lines, its layout and its undo
-- number. The layout is the order of the whole-line separators plus the
-- number of lines under each output marker. Output text is display and is
-- never saved, so a source line moved under an output marker was dropped by
-- the next :w. Separator text inside an ordinary line is left alone.
--   * A new change that alters the layout is taken back by restoring just
--     the lines it touched, joined to the same undo step, so marks elsewhere
--     stay put. A join at a cell's edge keeps whatever was typed with it:
--     <BS> at the start of a cell does nothing, the way it does in VSCode,
--     and . or a macro that repeats it loses no text. A change that empties
--     a cell leaves it one line to type on.
--   * The plugin's own rewrites of outputs and cells get undo steps of
--     their own, and outputs streaming in share one. u and <C-r> step over
--     them, so u takes back the user's last edit and not an output. :undo N,
--     :earlier and the like land exactly where they are sent.
--   * Undo and redo may land on any state of the current cell list. Landing
--     on a state from before a cell was added, removed or moved would pair
--     text with the wrong cells, so that jumps back to the last good state
--     by number, whichever way the history branched.
--   * Opening wipes the undo history and reads it back from the undo file.
--     A note saved next to that file says how far back it belongs to the
--     cell list that was saved.

-- The layout of `lines`: "C" for each cell separator, "O<n>" for each output
-- marker with the n output lines under it. Also returns the 0-based lines
-- where a cell has no source line left, nil when every cell has one.
local function boundary_seq(lines)
  local CS, OS = Notebook.CELL_SEP, Notebook.OUT_SEP
  local seq, empty = {}, nil
  local n            -- lines since an output marker, nil in a cell's source
  local bare = true  -- no source line yet in this cell
  for i = 1, #lines do
    local l = lines[i]
    if l == CS or l == OS then
      if n then
        seq[#seq + 1] = n
      elseif bare then
        empty = empty or {}
        empty[#empty + 1] = i - 1
      end
      if l == CS then
        seq[#seq + 1] = "C"
        n, bare = nil, true
      else
        seq[#seq + 1] = "O"
        n = 0
      end
    elseif n then
      n = n + 1
    else
      bare = false
    end
  end
  if n then
    seq[#seq + 1] = n
  elseif bare then
    empty = empty or {}
    empty[#empty + 1] = #lines
  end
  return table.concat(seq), empty
end

local function changenr(buf)
  if vim.api.nvim_get_current_buf() == buf then return vim.fn.changenr() end
  return vim.api.nvim_buf_call(buf, vim.fn.changenr)
end

-- Setting 'undolevels', even to the value it has, closes the open undo step.
local function close_step(buf)
  pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("noautocmd let &l:undolevels = &l:undolevels")
  end)
end

-- A small id for the current cell list, reused when a list comes back.
local function cells_id(nb)
  local t = {}
  for i, c in ipairs(nb.cells) do t[i] = c.id .. ":" .. c.cell_type end
  local key = table.concat(t, "\1")
  nb._ck_ids = nb._ck_ids or {}
  if not nb._ck_ids[key] then
    nb._ck_n = (nb._ck_n or 0) + 1
    nb._ck_ids[key] = nb._ck_n
  end
  return nb._ck_ids[key]
end

local function remember(nb, lines, seq, nr)
  nb._good = { lines = lines, seq = seq, nr = nr }
  nb._seen = nb._seen or {}
  nb._seen[nr] = nb._ck
  if nr > (nb._seq_max or 0) then nb._seq_max = nr end
  nb._seen_n = (nb._seen_n or 0) + 1
  if nb._seen_n > 5000 then   -- keep the recent history only
    local keep, rw = {}, {}
    for k, v in pairs(nb._seen) do if k == 0 or k > nr - 2000 then keep[k] = v end end
    for k in pairs(nb._rewrites or {}) do if k > nr - 2000 then rw[k] = true end end
    nb._seen, nb._seen_n, nb._rewrites = keep, vim.tbl_count(keep), rw
  end
  -- CursorMoved leaves the cursor alone until this catches up with a change
  nb._guard_tick = vim.api.nvim_buf_get_changedtick(nb.buf)
end

-- The plugin rewrote the buffer: the new layout and cell list are the good
-- ones. `before` is changenr() from just before the write, nil when the write
-- was joined to the change in progress on purpose. A write that opened an
-- undo step of its own holds nothing of the user's, so u and <C-r> step over
-- it, unless `how.edit` says the user asked for it: deleting an image or
-- clearing outputs. Stepping over one of those, u took back an edit of the
-- user's in some other cell instead. `how.clear` marks a clear, which u
-- cannot really take back, since the cells no longer have the outputs. The
-- step is closed, so the user's next keys start their own
-- instead of joining it. `how.chained` says the write was joined onto the
-- rewrite step before it. A write that went into a step the user still has
-- open, while typing or when a pasted data URI is swapped for a
-- placeholder, belongs to that step.
function M._record_boundaries(nb, before, how)
  local buf = nb.buf
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- lines added or taken away: U's line number may name another line now
  if nb._good and #lines ~= #nb._good.lines then nb._shifted = true end
  local nr = changenr(buf)
  local ck = cells_id(nb)
  if ck ~= nb._ck then nb._ck, nb._ck_nr = ck, nr end
  if before and (nr ~= before or (how and how.chained)) then
    nb._rewrites = nb._rewrites or {}
    nb._rewrites[nr] = not (how and how.edit) or nil
    if how and how.clear then
      nb._clears = nb._clears or {}
      nb._clears[nr] = true
    end
    close_step(buf)
  end
  remember(nb, lines, (boundary_seq(lines)), nr)
end

-- Rewrite every output region that no longer matches its cell's outputs,
-- joined to the change in progress, or with `own` as a step of the plugin's
-- own, which is all a write right after an undo can be.
function M._resync_outputs(nb, own)
  local CellMode = require("jupynvim.notebook.cellmode")
  local ranges = CellMode.ranges(nb.buf)
  local ids = {}
  for i, c in ipairs(nb.cells) do
    local r = ranges[i]
    if r then
      local want = c.cell_type == "code" and Notebook.output_lines(c) or {}
      local have = r.out_sep and vim.api.nvim_buf_get_lines(nb.buf, r.out_sep + 1, r.out_stop, false) or {}
      if (#want > 0) ~= (r.out_sep ~= nil) or not vim.deep_equal(want, have) then ids[c.id] = true end
    end
  end
  if next(ids) then M._apply_output_sync(nb, ids, not own and { join = true } or nil) end
end

-- Is `seq` a layout the current cells can have: one separator between each
-- pair, and at most one output marker per code cell.
local function valid_layout(nb, seq)
  local groups = vim.split(seq, "C", { plain = true })
  if #groups ~= #nb.cells then return false end
  for i, g in ipairs(groups) do
    if g ~= "" and not (g:match("^O%d+$") and nb.cells[i].cell_type == "code") then return false end
  end
  return true
end

-- Does the state numbered `nr`, laid out as `seq`, belong to the current
-- cell list? A state no event recorded, inside a macro or read back from
-- the undo file, does when it is no older than the list and fits it.
local function ours(nb, nr, seq, empty)
  local s = nb._seen and nb._seen[nr]
  if s ~= nil then return s == nb._ck end
  return nr >= (nb._ck_nr or 0) and not empty and valid_layout(nb, seq)
end

local function with_modifiable(buf, fn)
  local was = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  local ok, err = pcall(fn)
  vim.bo[buf].modifiable = was
  if not ok then error(err, 0) end
end

local function is_sep(l) return l == Notebook.CELL_SEP or l == Notebook.OUT_SEP end

-- Hide restored separator lines at once. The render that redraws the frames
-- is debounced, and the literal marker showed until then.
local function conceal_seps(nb, from, lines)
  for i, l in ipairs(lines) do
    if is_sep(l) then
      pcall(vim.api.nvim_buf_set_extmark, nb.buf, nb.border_ns, from + i - 1, 0, {
        end_col = #l, conceal = "", priority = 200,
      })
    end
  end
  -- a mark written outside a render pass: the next render starts from a clean namespace (markdiff.lua)
  require("jupynvim.notebook.markdiff").mark_full(nb)
end

-- Put back what a change did to the layout, joined to its undo step. Only
-- the lines it touched are rewritten. Returns what was done and the lines:
--   "quiet"    a join at a cell's edge, taken back with nothing lost
--   "kept"     a join that carried typed text, split so the text stays
--   "partial"  the separator and output lines put back, the rest kept
--   "back"     the whole change taken back
local function restore_region(nb, now, good)
  local buf = nb.buf
  local p = 1
  while p <= #now and p <= #good and now[p] == good[p] do p = p + 1 end
  local s = 0
  while s < #now - p + 1 and s < #good - p + 1 and now[#now - s] == good[#good - s] do s = s + 1 end
  local cur_last, good_last = #now - s, #good - s
  local win = vim.fn.bufwinid(buf)
  local cur = win ~= -1 and vim.api.nvim_win_get_cursor(win) or nil
  local rep, how, pos = {}, "back", nil

  if cur_last == good_last then
    -- As many lines as before, as after a :s that matched separator text:
    -- put back each separator and output line, and keep the rest of it.
    local out = false
    for i = 1, p - 1 do
      if good[i] == Notebook.CELL_SEP then out = false elseif good[i] == Notebook.OUT_SEP then out = true end
    end
    for i = p, good_last do
      local g = good[i]
      if g == Notebook.CELL_SEP then out = false end
      rep[#rep + 1] = (out or is_sep(g) or is_sep(now[i])) and g or now[i]
      if g == Notebook.OUT_SEP then out = true end
    end
    how = "back"
    for i, l in ipairs(rep) do
      if l ~= good[p + i - 1] then how = "partial"; break end
    end
  elseif cur_last == p and good_last == p + 1 then
    -- two lines became one
    local a, b, l = good[p], good[p + 1], now[p]
    if is_sep(a) and vim.startswith(l, a) then
      -- onto the separator above: <BS>, <C-w> or <C-u> at a cell's start
      rep = { a, l:sub(#a + 1) }
      how = rep[2] == b and "quiet" or "kept"
      if cur and cur[1] == p then pos = { p + 1, math.max(0, cur[2] - #a) } end
    elseif is_sep(b) and vim.endswith(l, b) then
      -- the separator below pulled up: J, gJ or <Del> at a cell's end. J
      -- adds a space, which goes again.
      local rest = l:sub(1, #l - #b)
      if vim.startswith(rest, a) and rest:sub(#a + 1):match("^%s*$") then rest = a end
      rep = { rest, b }
      how = rest == a and "quiet" or "kept"
      if cur and cur[1] == p then pos = { p, math.min(cur[2], #rest) } end
    else
      -- the separator itself was eaten into. Holding <BS> or <Del> is quiet.
      rep = { a, b }
      local held = (is_sep(a) and vim.endswith(l, b) and vim.startswith(a, l:sub(1, #l - #b)))
        or (is_sep(b) and vim.startswith(l, a) and vim.endswith(b, l:sub(#a + 1)))
      how = held and "quiet" or "back"
      if cur and cur[1] == p then
        pos = is_sep(a) and { p + 1, 0 } or { p, math.min(cur[2], #a) }
      end
    end
  else
    for i = p, good_last do rep[#rep + 1] = good[i] end
  end

  with_modifiable(buf, function()
    vim.api.nvim_buf_call(buf, function()
      pcall(vim.cmd, "undojoin")
      vim.api.nvim_buf_set_lines(buf, p - 1, cur_last, false, rep)
    end)
  end)
  conceal_seps(nb, p - 1, rep)
  if not pos and cur and cur[1] >= p and cur[1] <= math.max(cur_last, p) then
    -- onto the line the cursor was on, where it is now, not onto whatever
    -- took its number, such as a separator
    local text = now[cur[1]]
    if text and not is_sep(text) then
      for i, l in ipairs(rep) do
        if l == text then pos = { p + i - 1, cur[2] }; break end
      end
    end
    pos = pos or { math.min(cur[1], math.max(p + #rep - 1, p)), cur[2] }
    local l = rep[pos[1] - p + 1]
    if l and is_sep(l) then
      -- never on a separator: onto the source line next to it
      pos = { pos[1] > p and pos[1] - 1 or math.min(pos[1] + 1, p + #rep), 0 }
    end
  end
  if pos and win ~= -1 then pcall(vim.api.nvim_win_set_cursor, win, pos) end
  return how, vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

-- Give every emptied cell one empty line, joined to the change that emptied
-- it, the way vim keeps a line in a buffer dd empties and VSCode one in a
-- cleared cell. Without it the cursor sat on a separator, where every key
-- was taken back, and o opened its line in the next cell.
local function fill_empty(buf, empty)
  local win = vim.fn.bufwinid(buf)
  local cur = win ~= -1 and vim.api.nvim_win_get_cursor(win) or nil
  with_modifiable(buf, function()
    vim.api.nvim_buf_call(buf, function()
      for k = #empty, 1, -1 do
        pcall(vim.cmd, "undojoin")
        vim.api.nvim_buf_set_lines(buf, empty[k], empty[k], false, { "" })
      end
    end)
  end)
  if cur then
    -- parked on a separator next to an emptied cell: onto its new line
    for k, at in ipairs(empty) do
      if cur[1] == at or cur[1] == at + 1 then
        pcall(vim.api.nvim_win_set_cursor, win, { at + k, 0 })
        break
      end
    end
  end
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

-- u and <C-r> are about the user's edits. After one that took back or redid
-- a rewrite of the plugin's own, keep going, but never onto a state from
-- another cell list. `from` is the number the buffer was at before.
local function step_over_rewrites(nb, nr, from)
  local buf = nb.buf
  local rw = nb._rewrites or {}
  local function step(cmd)
    pcall(vim.api.nvim_buf_call, buf, function() vim.cmd("silent! " .. cmd) end)
  end
  local function landed_ours()
    local l = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local sq, em = boundary_seq(l)
    return ours(nb, changenr(buf), sq, em)
  end
  if nr < from then
    local undone = from
    while rw[undone] do
      local at = changenr(buf)
      step("undo")
      if changenr(buf) == at then break end
      if not landed_ours() then step("redo"); break end
      undone = at
    end
  else
    while rw[changenr(buf)] do
      local at = changenr(buf)
      step("redo")
      if changenr(buf) == at then break end
      if not landed_ours() then step("undo"); break end
    end
  end
end

-- `lines` is the buffer as the TextChanged handler read it. Returns true when
-- the change was taken back and there is nothing to act on. Otherwise returns
-- false and the lines to act on, which differ from `lines` when the buffer
-- moved on: an undo that kept going past an output, text kept from a join, a
-- line given to an emptied cell, or an output put back.
function M._guard_boundaries(nb, lines)
  local buf = nb.buf
  lines = lines or vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local good = nb._good
  if not good then M._record_boundaries(nb); return false, lines end
  local seq, empty = boundary_seq(lines)
  local nr = changenr(buf)

  if nr == good.nr or nr > (nb._seq_max or nr) then
    -- A new change, or more of the one in progress: every keystroke of an
    -- insert shares one undo number, so a Backspace across a cell's start
    -- mid-insert carries the last good state's number.
    if nr ~= good.nr then
      -- a change of the user's own, which also puts U's line back in step
      nb._redo_to, nb._shifted = nil, nil
    end
    if seq == good.seq then
      if empty then lines = fill_empty(buf, empty) end
      remember(nb, lines, seq, changenr(buf))
      if nb._outputs_stale then
        nb._outputs_stale = nil
        M._resync_outputs(nb)
        lines = nb._good.lines
      end
      return false, lines
    end
    local how, after = restore_region(nb, lines, good.lines)
    local aseq, aempty = boundary_seq(after)
    if aseq == good.seq and not aempty then
      remember(nb, after, aseq, changenr(buf))
      Render.refresh(nb, vim.fn.bufwinid(buf))
      if how == "partial" then
        vim.notify("jupynvim: separator and output lines are read-only, so that edit left them as they were.",
          vim.log.levels.WARN)
      elseif how == "back" then
        vim.notify(seq:gsub("%d", "") == good.seq:gsub("%d", "")
          and "jupynvim: outputs are read-only, so that edit was taken back."
          or "jupynvim: that edit would have merged or split cells, so it was taken back. " ..
             "Delete a cell with dd outside it, or add one with a or b.", vim.log.levels.WARN)
      end
      if how == "kept" or how == "partial" then return false, after end
      return true
    end
  elseif ours(nb, nr, seq, empty) then
    -- undo, redo or a jump onto a state of this cell list
    local jumped = nb._jumped
    nb._jumped = nil
    local CellMode = require("jupynvim.notebook.cellmode")
    local undid = not jumped and nr < good.nr and CellMode.last_key_undid()
    if not jumped and CellMode.last_key_stepped() then
      -- where each u came from, for a <C-r> an output cut off, see _redo_after_branch
      nb._redo_to = nb._redo_to or {}
      if nr < good.nr then
        table.insert(nb._redo_to, good.nr)
      else
        table.remove(nb._redo_to)
      end
      step_over_rewrites(nb, nr, good.nr)
      lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      seq = boundary_seq(lines)
    elseif not jumped then
      nb._redo_to = nil
    end
    remember(nb, lines, seq, changenr(buf))
    if undid then
      -- u takes back the user's edit, not an output. Stepping over the output
      -- a run wrote took its lines off the screen too, until the next edit,
      -- though the cells kept them. Put them back now. It starts a branch of
      -- the undo tree, and <C-r> gets past it through _redo_after_branch.
      if nb._clears and nb._clears[good.nr] then
        vim.notify("jupynvim: u cannot bring back cleared outputs. Run the cells again for them.",
          vim.log.levels.WARN)
      end
      M._resync_outputs(nb, true)
      return false, nb._good.lines
    end
    nb._outputs_stale = true
    return false, lines
  end

  -- An undo that would reach past a cell change, or a repair that did not
  -- hold: go back to the last good state by number. If history cannot get
  -- there, rebuild from the cells, which nothing broken has been synced into.
  pcall(vim.api.nvim_buf_call, buf, function() vim.cmd("silent! undo " .. good.nr) end)
  local after = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local aseq, aempty = boundary_seq(after)
  if aseq == good.seq and not aempty then
    remember(nb, after, aseq, changenr(buf))
  else
    M._populate_buffer(nb)
  end
  Render.refresh(nb, vim.fn.bufwinid(buf))
  vim.notify("jupynvim: undo inside a cell stops at the last cell change. " ..
    "Press u outside the cell to undo adding, deleting or moving cells.", vim.log.levels.WARN)
  return true
end

-- An output written after u, while a cell streams, starts a branch of the
-- undo tree, and <C-r> then says "Already at newest change" with the undone
-- edit one branch over. Cell mode calls this after a <C-r> that redid
-- nothing: go back to the state the last u came from.
function M._redo_after_branch(buf, before)
  local nb = Notebook.get(buf)
  if not (nb and nb._redo_to and #nb._redo_to > 0) then return end
  if changenr(buf) ~= before or not (nb._rewrites and nb._rewrites[before]) then return end
  local target = table.remove(nb._redo_to)
  nb._jumped = true
  pcall(vim.api.nvim_buf_call, buf, function() vim.cmd("silent! undo " .. target) end)
  M._sync_model(nb)
  Render.refresh(nb, vim.fn.bufwinid(buf))
end

-- Sync the cells from the buffer, putting a change TextChanged has not seen
-- yet through the guard first. A run key can arrive in the same read as the
-- <BS> that broke a boundary, and ":s/x/y/ | w" saves before TextChanged
-- fires at all, so both synced a broken layout into the cells.
function M._sync_model(nb)
  if nb._good and vim.api.nvim_buf_get_changedtick(nb.buf) ~= nb._guard_tick then
    M._guard_boundaries(nb)
  end
  nb:sync_from_buffer()
end

-- ---------- undo history across opens ----------

local function history_note(uf)
  return vim.fn.stdpath("state") .. "/jupynvim/undo/" .. vim.fn.sha256(uf) .. ".json"
end

local function read_note(uf)
  local f = uf and uf ~= "" and io.open(history_note(uf), "r")
  if not f then return nil end
  local ok, note = pcall(vim.json.decode, f:read("*a"))
  f:close()
  return ok and type(note) == "table" and note or nil
end

-- Written with the undo file on every save: how far back that history
-- belongs to the cell list saved with it, which of its steps are the
-- plugin's own rewrites, and which outputs showed expanded, hidden or cut to
-- their own number of lines. The undo file itself cannot say.
function M._note_history(nb, uf)
  local ut = vim.api.nvim_buf_call(nb.buf, vim.fn.undotree)
  local floor = nb._ck_nr or 0
  local rw = {}
  for k in pairs(nb._rewrites or {}) do if k >= floor then rw[#rw + 1] = k end end
  table.sort(rw)
  local views = { expanded = {}, hidden = {}, limits = vim.empty_dict() }
  for _, c in ipairs(nb.cells) do
    if c._output_expanded then table.insert(views.expanded, c.id) end
    if c._output_hidden then table.insert(views.hidden, c.id) end
    if c._output_limit then views.limits[c.id] = c._output_limit end
  end
  local path = history_note(uf)
  pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
  local f = io.open(path, "w")
  if not f then return end
  f:write(vim.json.encode({ hash = nb.saved_hash, cur = ut.seq_cur, last = ut.seq_last,
                            floor = floor, rewrites = rw, views = views }))
  f:close()
end

-- Show the outputs as the last save showed them, expanded, hidden or cut to
-- their own number of lines, before the first populate. Vim reads an undo file back only onto the very text it
-- was written from, and output rows are text. Opened cut or shown, a notebook
-- saved with an output expanded or hidden lost its undo history.
function M._restore_views(nb, uf)
  local note = read_note(uf)
  local views = note and note.views
  if type(views) ~= "table" then return end
  local function set(list)
    local s = {}
    for _, id in ipairs(type(list) == "table" and list or {}) do s[id] = true end
    return s
  end
  local expanded, hidden = set(views.expanded), set(views.hidden)
  local limits = type(views.limits) == "table" and views.limits or {}
  local any = false
  for _, c in ipairs(nb.cells) do
    c._output_expanded = expanded[c.id]
    c._output_hidden = hidden[c.id]
    local n = tonumber(limits[c.id])
    c._output_limit = n and n >= 1 and n % 1 == 0 and n or nil
    any = any or expanded[c.id] or hidden[c.id] or c._output_limit ~= nil
  end
  -- Worth it only on the very text the undo file was written from. Kept on a
  -- file changed since, an expanded output stayed uncut through whatever
  -- prints under that cell id now.
  if any and note.hash ~= vim.fn.sha256(table.concat((nb:to_lines()), "\n")) then
    for _, c in ipairs(nb.cells) do
      c._output_expanded, c._output_hidden, c._output_limit = nil, nil, nil
    end
  end
end

-- Open wipes the undo history, then reads it back from the undo file, so the
-- numbers recorded while the buffer was populated no longer name anything.
-- Start again from where the history stands. With nothing read back, an undo
-- to the root reads as change 0, which is this opened state. History read
-- back is trusted as far as the note saved with it says, and not at all
-- without one: a cell moved in that session would pair text with the wrong
-- cells.
function M._start_history(nb, uf)
  local buf = nb.buf
  local ut = vim.api.nvim_buf_call(buf, vim.fn.undotree)
  nb._seen, nb._seen_n, nb._rewrites, nb._outputs_stale = {}, 0, {}, nil
  nb._redo_to, nb._jumped, nb._shifted, nb._clears = nil, nil, nil, nil
  nb._seq_max = ut.seq_last
  local floor = 0
  if #ut.entries == 0 then
    nb._seen[0] = nb._ck
  else
    floor = ut.seq_last + 1
    local note = read_note(uf)
    if note and note.hash == nb.saved_hash and note.cur == ut.seq_cur
        and note.last == ut.seq_last and type(note.floor) == "number" then
      floor = note.floor
      for _, k in ipairs(type(note.rewrites) == "table" and note.rewrites or {}) do
        nb._rewrites[k] = true
      end
    end
  end
  nb._ck_nr = floor
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  remember(nb, lines, (boundary_seq(lines)), changenr(buf))
end

-- `how` goes to _record_boundaries: { edit = true } for a rewrite the user
-- asked for, which u takes back like any other change.
function M._populate_buffer(nb, how)
  local lines = nb:to_lines()
  vim.bo[nb.buf].modifiable = true
  local before = changenr(nb.buf)
  require("jupynvim.notebook.cellmode").keep_edit_cursor(nb.buf, function()
    vim.api.nvim_buf_set_lines(nb.buf, 0, -1, false, lines)
  end)
  M._record_boundaries(nb, before, how)
  vim.bo[nb.buf].modified = false
  -- cell command mode keeps the buffer non-modifiable; restore the lock
  -- after this (possibly async) repopulation
  if require("jupynvim.notebook.cellmode").is_command(nb.buf) then
    vim.bo[nb.buf].modifiable = false
  end
  -- Pre-conceal cell separator marker lines synchronously, before the
  -- debounced Render.refresh runs. Without this, the literal
  -- "# %%[jupynvim:cell-sep]" text flashes visible on screen for one or
  -- two redraw frames between buffer population and the first render.
  local sep = require("jupynvim.notebook").CELL_SEP
  local osep = require("jupynvim.notebook").OUT_SEP
  for i, line in ipairs(lines) do
    if line == sep or line == osep then
      pcall(vim.api.nvim_buf_set_extmark, nb.buf, nb.border_ns, i - 1, 0, {
        end_col = #line,
        conceal = "",
        priority = 200,
      })
    end
  end
  -- written outside a render pass: the next render starts from a clean namespace (markdiff.lua)
  require("jupynvim.notebook.markdiff").mark_full(nb)
  -- wrap=true with linebreak + breakindent gives word-wrapped editing for
  -- long content. The statuscolumn draws the left border on every
  -- continuation row, and render.lua's decoration provider (namespace
  -- jupynvim.notebook.rborder) draws the right border on every screen row of
  -- a source line that has room for it, wrapped rows included.
  for _, win in ipairs(vim.fn.win_findbuf(nb.buf)) do
    vim.api.nvim_win_call(win, function()
      vim.cmd("setlocal nolist signcolumn=no conceallevel=2 concealcursor=nc wrap linebreak breakindent breakindentopt=min:2,list:-1 nofoldenable foldmethod=manual nonumber relativenumber")
      -- The statuscolumn IS the cell gutter: per-cell line numbers,
      -- selection bar, and the cell's left border. The buffer number is
      -- baked in because the expression can evaluate while ANOTHER window
      -- is current. 'relativenumber' stays on only so cursor movement
      -- triggers gutter redraws; the gutter computes its own numbers.
      vim.opt_local.statuscolumn =
        string.format("%%!v:lua.require'jupynvim.notebook.cellmode'.statuscol(%d)", nb.buf)
      -- hanging indents for wrapped markdown list items
      vim.opt_local.formatlistpat = [[^\s*\(\d\+[.)]\|[-*+]\)\s\+]]
      vim.cmd([[setlocal showbreak=\ ]])
    end)
  end
  M._sync_treesitter_ranges(nb)
end

-- Restrict the treesitter Python parser to code-cell line ranges only.
-- Markdown cells contain words like "with both side bars" that the Python
-- parser tries to interpret as a `with` statement, which throws it into
-- error-recovery mode and corrupts highlighting in the next code cell
-- (the second `import` ends up captured as @variable.python instead of
-- @keyword.import.python). Treesitter's set_included_regions tells the
-- parser to ignore everything outside these byte ranges, so the Python
-- AST sees only code.
function M._sync_treesitter_ranges(nb)
  if not vim.treesitter then return end
  local ft = vim.bo[nb.buf].filetype
  local ok, parser = pcall(vim.treesitter.get_parser, nb.buf,
    vim.treesitter.language.get_lang(ft) or ft)
  if not ok or not parser then return end
  -- When the treesitter highlighter is active, turn off Vim's regex syntax.
  -- They otherwise both run: treesitter (scoped to code cells below) colors the
  -- code, while vim syntax knows nothing about our cell/output regions and
  -- paints every output line that starts with "#" as pythonComment, so printed
  -- output like `# transpose` rendered gray. Treesitter alone is enough; gate
  -- on the highlighter being active so configs without treesitter highlighting
  -- keep their syntax-based colors (the output mask uses hl_mode=replace, which
  -- covers that case too). Re-checked on every sync, so a filetype re-set that
  -- reloads syntax gets corrected on the next pass.
  pcall(function()
    local hltr = vim.treesitter.highlighter
    if hltr and hltr.active and hltr.active[nb.buf] and vim.bo[nb.buf].syntax ~= "" then
      vim.bo[nb.buf].syntax = ""
    end
  end)
  local _, ranges = nb:to_lines()
  local lines = vim.api.nvim_buf_get_lines(nb.buf, 0, -1, false)
  local regions = {}
  for _, r in ipairs(ranges) do
    if r.type == "code" and r.start < #lines and r.stop > r.start then
      local last_row = math.min(r.stop - 1, #lines - 1)
      local start_byte = vim.api.nvim_buf_get_offset(nb.buf, r.start)
      local last_line = lines[last_row + 1] or ""
      local end_byte = vim.api.nvim_buf_get_offset(nb.buf, last_row) + #last_line
      table.insert(regions, {
        { r.start, 0, start_byte, last_row, #last_line, end_byte },
      })
    end
  end
  -- Re-scope only when the parser isn't already scoped the way we want, but
  -- decide that by comparing our desired regions against the parser's CURRENT
  -- included_regions rather than a cached copy of our own last value.
  -- Something external resets the regions to the whole buffer after open: an
  -- LSP attaching, the kernel starting, or nvim-treesitter re-initialising the
  -- parser when FileType fires. A self-keyed cache never notices, so the
  -- re-sync no-ops and the cells parse as plain markdown+separator+code soup
  -- (the "leader-nB too fast renders plain" report). Comparing actual-vs-
  -- desired self-heals after any such reset while still skipping the genuine
  -- no-op case, so we don't force a full tree invalidation on every keystroke
  -- (which races indentexpr: treesitter indent returns -1 against a freshly
  -- invalidated tree, dropping autoindent after `:`). Byte offsets shift on
  -- every keystroke, so compare row boundaries only; treesitter's own
  -- incremental parser handles intra-line edits inside an existing region.
  local function row_signature(regs)
    local parts = {}
    for i, region in ipairs(regs) do
      local rng = region[1]
      if rng then parts[i] = (rng[1] or 0) .. ":" .. (rng[4] or 0) end
    end
    return table.concat(parts, ",")
  end
  local want_sig = row_signature(regions)
  local ok_cur, current = pcall(parser.included_regions, parser)
  local have_sig = ok_cur and row_signature(current) or nil
  if want_sig == have_sig then return end
  pcall(parser.set_included_regions, parser, regions)
end

-- Indent-guide plugins (snacks.indent, mini.indentscope, indent-blankline)
-- draw guides from leading whitespace. Our output lines are indented two
-- spaces, so the blank lines between output blocks pick up stray guide marks
-- (the "gray dashes between each \n"). A notebook buffer renders its own
-- structure, so turn those plugins off per-buffer. Each is a no-op if the
-- plugin isn't installed.
function M._disable_indent_guides(buf)
  pcall(function() vim.b[buf].snacks_indent = false end)
  pcall(function() vim.b[buf].miniindentscope_disable = true end)
  pcall(function() vim.b[buf].indent_blankline_enabled = false end)
  pcall(function() require("ibl").setup_buffer(buf, { enabled = false }) end)
end

function M._attach_autocmds(buf)
  local group = vim.api.nvim_create_augroup("Jupynvim_" .. buf, { clear = true })

  -- Force window options + close duplicates whenever the notebook buf
  -- appears. Also reassert the kernel-language filetype if anything
  -- knocked it back to json (Neovim's default for .ipynb).
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinNew", "WinEnter", "BufEnter" }, {
    group = group, buffer = buf,
    callback = function()
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        -- Unset means no live notebook here yet: :bdelete clears b: vars but
        -- keeps this buffer-local autocmd, and on the next :e it fires before
        -- M.open is done. Guessing "python" then started pyright on a Julia
        -- notebook (#32), and nothing ever detached it.
        local want_ft = vim.b[buf].jupynvim_filetype
        if not want_ft then return end
        if vim.bo[buf].filetype ~= want_ft then
          vim.bo[buf].filetype = want_ft
        end
        -- Re-assert vim's regex-based indent so nvim-treesitter's
        -- FileType handler (which fires when filetype is set) doesn't
        -- silently rebind indentexpr to its parse-tree-dependent version.
        if want_ft == "python" then
          pcall(function() vim.bo[buf].indentexpr = "python#GetIndent(v:lnum)" end)
        end
        -- Re-setting filetype above (when something knocked it off "python")
        -- re-fires FileType, which makes nvim-treesitter rebuild the parser
        -- with the whole buffer as one region; the cells then render as plain
        -- markdown+code soup. Re-scope to code cells. _sync is self-healing, so
        -- this is a cheap no-op (a row-signature compare, no re-parse) whenever
        -- the regions are already correct.
        local nb_for_ts = Notebook.get(buf)
        if nb_for_ts then pcall(M._sync_treesitter_ranges, nb_for_ts) end
        M._disable_indent_guides(buf)  -- snacks/ibl re-enable per event; reassert
        local wins = vim.fn.win_findbuf(buf)
        for _, win in ipairs(wins) do
          vim.api.nvim_win_call(win, function()
            vim.cmd("setlocal nolist signcolumn=no conceallevel=2 concealcursor=nc wrap linebreak breakindent breakindentopt=min:2,list:-1 nofoldenable foldmethod=manual nonumber relativenumber")
            -- buffer number baked in: the expression can evaluate while
            -- ANOTHER window is current (see _populate_buffer)
            vim.opt_local.statuscolumn =
              string.format("%%!v:lua.require'jupynvim.notebook.cellmode'.statuscol(%d)", buf)
            -- hanging indents for wrapped markdown list items
            vim.opt_local.formatlistpat = [[^\s*\(\d\+[.)]\|[-*+]\)\s\+]]
            vim.cmd([[setlocal showbreak=\ ]])
          end)
        end
        if #wins > 1 then
          for i = 2, #wins do
            pcall(vim.api.nvim_win_close, wins[i], true)
          end
        end
      end)
    end,
  })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      if not nb then return end
      M._save(nb)
      pcall(M._persist_cursor_positions, nb, buf)
    end,
  })
  -- LSP may attach after the kernel started (timing depends on lazy
  -- loading). If so, the start_kernel didChangeConfiguration call missed
  -- this client - re-push the kernel's pythonPath now.
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group, buffer = buf,
    callback = function(args)
      -- Defensively detach blocklisted LSPs. Our manual attach path skips
      -- them, but other paths (LazyVim auto-attach, FileType handlers)
      -- might still attach them, so catch them here too.
      local blocklist = {}
      for _, n in ipairs(M.config.lsp_blocklist or {}) do blocklist[n] = true end
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if client and blocklist[client.name] then
        pcall(vim.lsp.buf_detach_client, args.buf, args.data.client_id)
        return
      end
      local nb = Notebook.get(buf)
      -- For clients that advertise notebookDocumentSync (ty etc.), send
      -- the LSP notebook protocol's didOpen so they receive proper cell
      -- structure instead of choking on our rendered-cell textDocument view.
      if nb and client then
        pcall(function()
          require("jupynvim.lsp.notebook").on_attach(buf, nb, client)
        end)
      end
      if nb and nb.kernel_python_path then
        vim.schedule(function()
          M._sync_lsp_python_path(buf, nb.kernel_python_path, nb.kernel_extra_paths)
        end)
      end
      -- An attaching LSP (and the nvim-treesitter FileType handling it can
      -- trigger) often resets the parser's included_regions back to the whole
      -- buffer, so code cells render plain until the next edit. This is the
      -- "leader-nB too fast renders plain" path, since running cells starts the
      -- kernel which is what makes the LSP attach. Re-scope once the attach
      -- settles. _sync is self-healing, so it's a no-op when nothing reset it.
      if nb then
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(buf) then pcall(M._sync_treesitter_ranges, nb) end
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      if not nb then return end
      -- One read of the buffer serves the boundary check, the modified check
      -- and the sync. A change that broke a cell boundary is taken back first,
      -- which leaves the buffer as it was at the last good state, already
      -- synced. When the guard moved the buffer on and let it stand, it hands
      -- back the lines it ended on.
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local took
      took, lines = M._guard_boundaries(nb, lines)
      -- CursorMoved came before this and left a cursor in a layout that was
      -- not checked yet alone. Now that it holds, keep the cursor in its cell.
      require("jupynvim.notebook.cellmode").clamp_to_cell(buf)
      if took then return end
      -- Mark the buffer modified IF the current text actually differs from
      -- the last-saved state. Vim's automatic modified tracking depends on a
      -- saved-tick reference that we never update because BufWriteCmd
      -- bypasses the normal :w path - after `u` to revert previous-session
      -- edits, vim sometimes leaves modified=false even though the buffer
      -- differs from on-disk content, so :wqa would skip the buffer.
      -- Comparing against saved_hash fixes that without falsely flagging
      -- the buffer as modified on internal repaint events (rundo,
      -- treesitter region updates, etc.) that fire TextChanged but don't
      -- actually change visible text.
      -- Only while the flag is off: setting it again when it is on marks the
      -- status lines and the window for another redraw, and a typed key then
      -- brought two redraw cycles instead of one (and the hash of the whole
      -- buffer on every key).
      if nb.saved_hash and not vim.bo[buf].modified then
        local current = vim.fn.sha256(table.concat(lines, "\n"))
        if current ~= nb.saved_hash then
          pcall(vim.api.nvim_set_option_value, "modified", true, { buf = buf })
        end
      end
      -- Sync cell.source from buffer so render's content-driven filters
      -- (e.g., markdown image placeholder presence) reflect undo/redo
      -- restoring text. Without this, `u` brings the line back visually
      -- but cell.source still says it's gone, so the gif never re-renders.
      nb:sync_from_buffer(lines)
      -- If the user pasted a `data:image/...;base64,...` URI into a markdown
      -- cell, replace it with a short `jupynvim-img:N` placeholder and stash
      -- the originals so render can transmit + animate the image. Without
      -- this, the giant base64 stays inline in the buffer (laggy) and the
      -- image never displays until reopen.
      local Embedded = require("jupynvim.notebook.embedded")
      local needs_repop = false
      for _, c in ipairs(nb.cells) do
        -- Only repop when preprocess_incremental ACTUALLY rewrites the
        -- source (i.e. found a real `![alt](data:image/...;base64,...)` URI
        -- that needs replacing with a placeholder). Just having the literal
        -- string "data:image" inside descriptive text or fenced code does
        -- not require a repop. _populate_buffer resets modified=false, so
        -- spurious repops silently throw away the user's pending changes
        -- when :qa or :wqa runs next.
        if c.cell_type == "markdown" and c.source and c.source:find("data:image", 1, true) then
          local before = c.source
          local after = Embedded.preprocess_incremental(c.id, c.source)
          if after ~= before then
            c.source = after
            needs_repop = true
          end
        end
      end
      if needs_repop then
        local cur = vim.api.nvim_win_get_cursor(0)
        M._populate_buffer(nb)
        pcall(vim.api.nvim_win_set_cursor, 0,
          { math.min(cur[1], vim.api.nvim_buf_line_count(buf)), cur[2] })
        -- We just rewrote the buffer to swap a pasted data:URI with the
        -- short placeholder; that's a real edit, not a no-op. Keep the
        -- modified flag set so :wqa actually triggers BufWriteCmd.
        pcall(vim.api.nvim_set_option_value, "modified", true, { buf = buf })
      end
      Render.refresh(nb, vim.fn.bufwinid(buf))
      M._sync_treesitter_ranges(nb)
      -- Push cell-array diff to notebook-aware LSPs (ty etc.).
      pcall(function() require("jupynvim.lsp.notebook").on_text_change(buf, nb) end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      -- On its own backend, and only while that runs: a wipe never spawns a
      -- backend to close a session it never had.
      local cl = nb and nb.session_id and M._live_client(nb)
      if cl then cl:call("close", { session_id = nb.session_id }, function() end) end
      pcall(function() require("jupynvim.lsp.notebook").on_close(buf) end)
      Notebook.remove(buf)
      pcall(Image.delete_all)
    end,
  })
  -- Refresh borders whenever window dimensions or buffer focus changes;
  -- width is computed from the active window, so cells need re-rendering
  -- when switching between buffers/windows or resizing.
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized", "BufWinEnter", "BufEnter", "WinEnter" }, {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      if not nb then return end
      vim.schedule(function() Render.refresh(nb, vim.fn.bufwinid(buf)) end)
    end,
  })
  -- Note: we do NOT re-place images on scroll. With Ghostty 1.3 the placement
  -- escape interleaves with Neovim's own TUI writes, causing the image to land
  -- at unpredictable screen positions on every re-draw. Placing once at run
  -- time is the cleanest behavior until Ghostty fully implements Unicode
  -- placeholder mode (which lets the image stick to buffer text).
end

-- Persist where the cursor last sat in each cell + the active position, to a
-- sidecar state file, so reopening this notebook restores it (see
-- _restore_cursor_positions). Called on save and on quit.
-- Cell identity for the sidecar: in-memory cell ids are regenerated on every
-- open (they aren't written to disk), so they can't key positions across a
-- reopen. We key by cell INDEX and validate with the cell's first source line
-- as a fingerprint, so a structurally-changed notebook won't restore a position
-- into the wrong cell (the fingerprint won't match -> we skip it).
local function _cell_fp(buf, r)
  return vim.api.nvim_buf_get_lines(buf, r.start, r.start + 1, false)[1] or ""
end

function M._persist_cursor_positions(nb, buf)
  if not (nb and buf and vim.api.nvim_buf_is_valid(buf)) then return end
  local key = vim.api.nvim_buf_get_name(buf)
  if not key or key == "" then return end
  local CellMode = require("jupynvim.notebook.cellmode")
  local ranges = CellMode.ranges(buf)
  local entry = { cells = {} }
  for idx, pos in pairs(CellMode.get_positions(buf)) do
    local r = ranges[idx]
    if r and pos[1] then
      table.insert(entry.cells,
        { idx = idx, line = pos[1] - 1 - r.start, col = pos[2] or 0, fp = _cell_fp(buf, r) })
    end
  end
  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    local cl = vim.api.nvim_win_get_cursor(win)
    local idx = CellMode.cell_idx_at(buf, cl[1])
    local r = ranges[idx]
    if r then
      entry.last = { idx = idx, line = cl[1] - 1 - r.start, col = cl[2], fp = _cell_fp(buf, r) }
    end
  end
  pcall(require("jupynvim.notebook.cursor_persist").save, key, entry)
end

-- Restore per-cell remembered lines (the orange anchors) and the active cursor
-- from the sidecar, after the notebook is populated + attached on open.
function M._restore_cursor_positions(nb, buf, win)
  if not (nb and buf and vim.api.nvim_buf_is_valid(buf)) then return end
  local entry = require("jupynvim.notebook.cursor_persist").load(vim.api.nvim_buf_get_name(buf))
  if not entry then return end
  local CellMode = require("jupynvim.notebook.cellmode")
  local ranges = CellMode.ranges(buf)
  local function clamp(r, off)
    return math.max(r.start + 1, math.min(r.start + (off or 0) + 1, r.stop))
  end
  for _, c in ipairs(entry.cells or {}) do
    local r = ranges[c.idx]
    if r and _cell_fp(buf, r) == c.fp then
      CellMode.set_position(buf, c.idx, clamp(r, c.line), c.col or 0)
    end
  end
  if entry.last and win and win ~= -1 then
    local r = ranges[entry.last.idx]
    if r and _cell_fp(buf, r) == entry.last.fp then
      pcall(vim.api.nvim_win_set_cursor, win, { clamp(r, entry.last.line), entry.last.col or 0 })
    end
  end
end

function M._save(nb)
  M._sync_model(nb)
  local cl = M._nb_client(nb)
  -- a remote round trip can take far longer than a local one
  local timeout = nb.alias and 30000 or 5000
  local Embedded = require("jupynvim.notebook.embedded")
  local incoming = {}
  for _, c in ipairs(nb.cells) do
    local src = c.source or ""
    if c.cell_type == "markdown" then
      src = Embedded.postprocess(c.id, src)
    end
    table.insert(incoming, {
      id = c.id,
      cell_type = c.cell_type or "code",
      source = src,
    })
  end
  -- Synchronous RPC. BufWriteCmd has to block until the on-disk file is
  -- actually written; if we return early, :wqa quits before the save
  -- completes and the file is left in whatever state was before this
  -- write, which is what was making :wqa appear to drop changes.
  local rerr, rres = cl:call_sync("replace_cells",
    { session_id = nb.session_id, cells = incoming }, timeout)
  if rerr then
    vim.notify("replace_cells failed: " .. tostring(rerr), vim.log.levels.ERROR)
    return
  end
  if rres and rres.ids then
    for i, new_id in ipairs(rres.ids) do
      if nb.cells[i] then nb.cells[i].id = new_id end
    end
  end
  local serr = cl:call_sync("save", { session_id = nb.session_id }, timeout)
  if serr then
    vim.notify("save failed: " .. tostring(serr), vim.log.levels.ERROR)
    return
  end
  if vim.api.nvim_buf_is_valid(nb.buf) then
    vim.bo[nb.buf].modified = false
    -- Refresh the saved-state hash so subsequent TextChanged checks compare
    -- against the post-save buffer text, not the pre-save one.
    nb.saved_hash = vim.fn.sha256(
      table.concat(vim.api.nvim_buf_get_lines(nb.buf, 0, -1, false), "\n"))
    -- Persist undo history to disk. Vim's normal :w would do this for any
    -- buffer with undofile=true, but our BufWriteCmd handles save manually
    -- via the backend, bypassing vim's write path. Call wundo so subsequent
    -- session opens can rundo and restore undo across the gap.
    if vim.bo[nb.buf].undofile then
      local uf = vim.api.nvim_buf_call(nb.buf, function() return vim.fn.undofile(nb.path) end)
      if uf ~= "" then
        vim.api.nvim_buf_call(nb.buf, function()
          pcall(vim.cmd, "silent! wundo! " .. vim.fn.fnameescape(uf))
        end)
        pcall(M._note_history, nb, uf)
      end
    end
  end
end

-- ---------- public API (called by keymaps) ----------

-- An execute the backend refused, shown. "kernel not started" alone is
-- unactionable: while a start is in flight (first use may be pip-installing
-- ipykernel into the env) it is said calmly, asking for the run that was
-- refused again (`retry`, "Run the cell again" when not given); otherwise
-- the actual start failure goes with it.
local function show_execute_error(nb, err, retry)
  if tostring(err):find("kernel not started") then
    if nb.kernel_starting then
      vim.notify("jupynvim: kernel is still starting (first use of an env may install ipykernel; can take a minute). "
        .. (retry or "Run the cell again") .. " once \"kernel started\" appears.",
        vim.log.levels.WARN)
      return
    elseif nb.kernel_error then
      err = tostring(err) .. "\n  last start_kernel error: " .. nb.kernel_error
    end
  end
  vim.notify("execute: " .. tostring(err), vim.log.levels.ERROR)
end

function M.run_cell(buf, opts)
  opts = opts or {}
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cell_id, range = nb:cell_at_line(lnum)
  if not cell_id then return end
  local cell = nb:get_cell(cell_id)
  -- Push current source to backend, then execute
  local cl = M._nb_client(nb)
  cl:call("update_cell_source", { session_id = nb.session_id, cell_id = cell.id, source = cell.source }, function(err)
    if err then
      vim.notify("update_cell_source: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    -- For markdown cells, just re-render
    if cell.cell_type == "markdown" then
      vim.schedule(function() Render.refresh(nb, vim.fn.bufwinid(buf)) end)
      if opts.advance then vim.schedule(function() M._advance_after_run(buf) end) end
      return
    end
    nb:mark_queued(cell.id)
    nb:ran_through(cl)
    Render.refresh(nb, vim.fn.bufwinid(buf))
    cl:call("execute", { session_id = nb.session_id, cell_id = cell.id }, function(err2)
      if err2 then
        nb:unqueue(cell.id)
        Render.refresh(nb, vim.fn.bufwinid(buf))
        show_execute_error(nb, err2)
      end
    end)
    if opts.advance then
      vim.schedule(function() M._advance_after_run(buf) end)
    end
  end)
end

-- Run-and-advance the way VSCode and JupyterLab do it. An existing next cell
-- is selected in command mode, from edit or insert mode alike, and only a
-- cell created at the end is opened for editing. Moving just the cursor used
-- to be undone by the edit-mode clamp, so <S-CR> while editing never left the
-- cell it ran.
function M._advance_after_run(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local win = vim.fn.bufwinid(buf)
  if win == -1 then return end
  local CellMode = require("jupynvim.notebook.cellmode")
  local cur = CellMode.cell_idx_at(buf, vim.api.nvim_win_get_cursor(win)[1])
  local inserting = vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
  if cur < #CellMode.ranges(buf) then
    if inserting then vim.cmd("stopinsert") end
    if not CellMode.is_command(buf) then CellMode.enter_command(buf) end
    CellMode.goto_cell(buf, cur + 1)
    return
  end
  M.add_cell(buf, "below", function()
    if CellMode.is_command(buf) then CellMode.enter_edit(buf) end
    if inserting then vim.cmd("startinsert") end
  end)
end

-- Run `cells` the way JupyterLab does: every cell is marked queued ("[*]")
-- up front, then they go to the kernel in order, each sent once the one
-- before it was taken. The backend's execute answers on submission, not
-- completion, so within a moment they are all at the kernel, which runs them
-- one at a time; the queued badge is what shows the cells still waiting
-- behind the running one. The first refusal is shown, as run_cell shows it,
-- and ends the run: every cell after it would get the same answer (a kernel
-- not started yet, a session the backend does not have), and none of them
-- was asked for alone. The cells that never made it are released.
-- `retry` names the run to ask for again while the kernel is still starting.
local function run_chain(nb, cells, retry)
  if #cells == 0 then return end
  local buf = nb.buf
  -- resolve the client BEFORE marking anything: a remote backend that has
  -- to be respawned can raise here, and nothing would release the cells
  local cl = M._nb_client(nb)
  for _, c in ipairs(cells) do nb:mark_queued(c.id) end
  nb:ran_through(cl)
  Render.refresh(nb, vim.fn.bufwinid(buf))
  local i = 0
  local function fail(show)
    for j = i, #cells do nb:unqueue(cells[j].id) end
    -- the notebook was closed while the run was still being submitted:
    -- "no session" is expected, not news
    if Notebook.get(buf) ~= nb then return end
    Render.refresh(nb, vim.fn.bufwinid(buf))
    show()
  end
  local function step()
    i = i + 1
    local c = cells[i]
    if not c then return end
    cl:call("update_cell_source", { session_id = nb.session_id, cell_id = c.id, source = c.source }, function(err)
      if err then
        return fail(function() vim.notify("update_cell_source: " .. tostring(err), vim.log.levels.ERROR) end)
      end
      cl:call("execute", { session_id = nb.session_id, cell_id = c.id }, function(err2)
        if err2 then
          return fail(function() show_execute_error(nb, err2, retry) end)
        end
        step()
      end)
    end)
  end
  step()
end

function M.run_all(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local cells = {}
  for _, c in ipairs(nb.cells) do
    if c.cell_type == "code" then cells[#cells + 1] = c end
  end
  run_chain(nb, cells, "Run all again")
end

-- the code cells above the cursor's cell
function M.run_above(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local cur_id = nb:cell_at_line(vim.api.nvim_win_get_cursor(0)[1])
  local cells = {}
  for _, c in ipairs(nb.cells) do
    if c.id == cur_id then break end
    if c.cell_type == "code" then cells[#cells + 1] = c end
  end
  run_chain(nb, cells, "Run the cells above again")
end

-- the cursor's cell and the code cells below it
function M.run_below(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local cur_id = nb:cell_at_line(vim.api.nvim_win_get_cursor(0)[1])
  local seen = false
  local cells = {}
  for _, c in ipairs(nb.cells) do
    if c.id == cur_id then seen = true end
    if seen and c.cell_type == "code" then cells[#cells + 1] = c end
  end
  run_chain(nb, cells, "Run this cell and the ones below again")
end

-- Cell adds, deletes and moves change the cells only when the backend
-- answers. Keys already typed ran against the layout from before: a macro,
-- :normal, fast typing, or any key over a remote backend's round trip. b then
-- dd deleted the cell b was adding to, and dd then u undid the add. Each op
-- waits for the one before it, and cell mode's keys wait for the op they ran.
-- vim.wait runs the answer's callback and leaves typed keys queued.
M._cellops = M._cellops or {}   -- buf -> ops in flight
local function cellop_begin(buf) M._cellops[buf] = (M._cellops[buf] or 0) + 1 end
local function cellop_end(buf) M._cellops[buf] = math.max(0, (M._cellops[buf] or 1) - 1) end
function M._settle(buf)
  if (M._cellops[buf] or 0) > 0 then
    vim.wait(10000, function() return (M._cellops[buf] or 0) == 0 end, 5)
  end
end

-- Record a cell-level mutation for `u`. Done here rather than in the keymaps:
-- add/delete have several entry points (cell-mode keys, <leader>na/nb/nd, the
-- :Jupynvim* commands) and recording per keymap covered only one of them.
local function record_undo(buf, entry, no_record)
  if type(no_record) == "function" then
    -- a cell undo or redo replays the operation: its function takes the
    -- entry now that the operation has landed. An error in it must not stop
    -- the redraw that follows. A function is a true no_record too, so the
    -- line below keeps the entry off the stacks.
    local ok, err = pcall(no_record, entry)
    if not ok then vim.notify("jupynvim: cell history: " .. tostring(err), vim.log.levels.ERROR) end
  end
  if no_record then return end
  pcall(function() require("jupynvim.notebook.cellmode").push_undo(buf, entry) end)
end

-- `cb(index)` fires once the cell actually exists, after the backend answers
-- and the buffer has been repopulated. Callers that need to fill the new cell
-- must use it: the insert is async, so anything scheduled on the next tick
-- races the RPC and writes into the pre-insert buffer layout.
-- `no_record` suppresses the undo entry while an undo is being replayed.
function M.add_cell(buf, where, cb, no_record)
  M._settle(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cur_id, range = nb:cell_at_line(lnum)
  local _, cur_idx = nb:get_cell(cur_id)
  local insert_at  -- 0-based after_index
  if where == "above" then
    insert_at = (cur_idx or 1) - 2  -- after the previous cell
    if insert_at < -1 then insert_at = -1 end
  else
    insert_at = (cur_idx or 1) - 1
  end

  local cl = M._nb_client(nb)
  cellop_begin(buf)
  cl:call("insert_cell", { session_id = nb.session_id, after_index = insert_at, cell_type = "code" }, function(err, res)
    cellop_end(buf)
    if err then vim.notify("insert: " .. tostring(err), vim.log.levels.ERROR); return end
    -- Insert into local cells
    table.insert(nb.cells, insert_at + 2, { id = res.cell_id, cell_type = "code", source = "", outputs = {} })
    M._populate_buffer(nb)
    Render.refresh(nb, vim.fn.bufwinid(buf))
    -- Into the new cell, and while editing, keep editing there
    require("jupynvim.notebook.cellmode").goto_cell(buf, insert_at + 2)
    record_undo(buf, { op = "insert", id = res.cell_id }, no_record)
    if cb then cb(insert_at + 2) end
  end)
end

-- Fill an existing cell from `lines`, in the MODEL (the buffer is regenerated
-- from it, so writing buffer lines directly gets wiped by the next repopulate)
-- and on the backend, so a save or reopen keeps the content.
function M.set_cell_content(buf, idx, lines, cell_type)
  local nb = Notebook.get(buf)
  local cell = nb and nb.cells[idx]
  if not cell then return end
  cell.source = table.concat(lines or {}, "\n")
  if cell_type then cell.cell_type = cell_type end
  cell.outputs = {}
  M._populate_buffer(nb, { edit = true })
  Render.refresh(nb, vim.fn.bufwinid(buf))
  vim.bo[buf].modified = true   -- after the repopulate, which resets it
  -- A refusal is shown, as set_cell_type shows it: the content is in the
  -- model, and the next :w sends every cell again (replace_cells).
  local cl = M._nb_client(nb)
  cl:call("update_cell_source",
    { session_id = nb.session_id, cell_id = cell.id, source = cell.source }, function(err)
      if err then
        vim.notify("update_cell_source backend sync failed: " .. tostring(err), vim.log.levels.WARN)
      end
    end)
  if cell_type and cell_type ~= "code" then
    cl:call("set_cell_type",
      { session_id = nb.session_id, cell_id = cell.id, cell_type = cell_type }, function(err)
        if err then
          vim.notify("set_cell_type backend sync failed: " .. tostring(err), vim.log.levels.WARN)
        end
      end)
  end
end

function M.delete_cell(buf, no_record)
  M._settle(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cur_id = nb:cell_at_line(lnum)
  if not cur_id then return end
  -- Snapshot before the backend drops it, so u can put it back.
  local doomed, doomed_idx = nb:get_cell(cur_id)
  local snapshot = doomed and {
    op = "delete",
    id = doomed.id,
    index = doomed_idx,
    lines = vim.split(doomed.source or "", "\n", { plain = true }),
    cell_type = doomed.cell_type,
  } or nil
  local cl = M._nb_client(nb)
  cellop_begin(buf)
  cl:call("delete_cell", { session_id = nb.session_id, cell_id = cur_id }, function(err)
    cellop_end(buf)
    if err then vim.notify("delete: " .. tostring(err), vim.log.levels.ERROR); return end
    -- Remove locally
    for i, c in ipairs(nb.cells) do
      if c.id == cur_id then table.remove(nb.cells, i); break end
    end
    if snapshot then record_undo(buf, snapshot, no_record) end
    if #nb.cells == 0 then
      cellop_begin(buf)
      cl:call("insert_cell", { session_id = nb.session_id, after_index = -1, cell_type = "code" }, function(err, res)
        cellop_end(buf)
        if err then vim.notify("insert: " .. tostring(err), vim.log.levels.ERROR) end
        if res then table.insert(nb.cells, { id = res.cell_id, cell_type = "code", source = "", outputs = {} }) end
        M._populate_buffer(nb)
        Render.refresh(nb, vim.fn.bufwinid(buf))
      end)
    else
      M._populate_buffer(nb)
      Render.refresh(nb, vim.fn.bufwinid(buf))
    end
  end)
end

function M.move_cell(buf, delta, no_record)
  M._settle(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cur_id = nb:cell_at_line(lnum)
  if not cur_id then return end
  local cl = M._nb_client(nb)
  cellop_begin(buf)
  cl:call("move_cell", { session_id = nb.session_id, cell_id = cur_id, delta = delta }, function(err, res)
    cellop_end(buf)
    if err then vim.notify("move: " .. tostring(err), vim.log.levels.ERROR); return end
    -- Apply locally
    local idx
    for i, c in ipairs(nb.cells) do if c.id == cur_id then idx = i; break end end
    if not idx then return end
    local new_idx = math.max(1, math.min(#nb.cells, idx + delta))
    local cell = table.remove(nb.cells, idx)
    table.insert(nb.cells, new_idx, cell)
    if new_idx ~= idx then
      record_undo(buf, { op = "move", id = cur_id, delta = new_idx - idx }, no_record)
    end
    M._populate_buffer(nb)
    Render.refresh(nb, vim.fn.bufwinid(buf))
    -- The selection travels with the cell. Left behind, a second <leader>nj
    -- moved the cell that had swapped into its place, undoing the first.
    require("jupynvim.notebook.cellmode").goto_cell(buf, new_idx)
  end)
end

function M.set_cell_type(buf, t)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cur_id = nb:cell_at_line(lnum)
  if not cur_id then return end
  local cell = nb:get_cell(cur_id)
  if not cell then return end
  if cell.cell_type == t then return end
  -- Update local state synchronously. Doing this in the RPC callback meant a
  -- :w fired immediately after <leader>nm raced the callback and saved the
  -- old type. Buffer text doesn't change so we also have to flip `modified`
  -- by hand or :wqa skips the buffer entirely.
  cell.cell_type = t
  if t ~= "code" then cell.outputs = {}; cell.execution_count = nil end
  pcall(vim.api.nvim_set_option_value, "modified", true, { buf = buf })
  M._sync_treesitter_ranges(nb)
  Render.refresh(nb, vim.fn.bufwinid(buf))
  -- LSPs aren't notified of cell-type changes (no didChange fires - the
  -- buffer text is unchanged), so any diagnostics they published while the
  -- cell was code remain in the diagnostic store and stay visible on the
  -- now-markdown lines. Re-call show() so our diag.filter runs against the
  -- updated cell types and the stale diagnostics get hidden.
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.diagnostic.show, nil, buf)
    end
  end)
  -- Backend sync as a side effect. _save's replace_cells already propagates
  -- the type on next save, so this is mostly to keep the in-memory backend
  -- model consistent for read-side RPCs (kernel completion, debug dumps).
  local cl = M._nb_client(nb)
  cl:call("set_cell_type", { session_id = nb.session_id, cell_id = cur_id, cell_type = t }, function(err)
    if err then
      vim.notify("set_cell_type backend sync failed: " .. tostring(err), vim.log.levels.WARN)
    end
  end)
end

-- Push a python interpreter path to any pyright/basedpyright/pylsp clients
-- attached to this buffer. Without this, basedpyright uses its bundled
-- interpreter (no numpy / no project deps) and shows spurious
-- "Import 'numpy' could not be resolved" diagnostics on every notebook.
function M._sync_lsp_python_path(buf, py_path, extra_paths)
  if not py_path or py_path == "" then return end
  extra_paths = extra_paths or {}
  local clients = vim.lsp.get_clients({ bufnr = buf })
  for _, client in ipairs(clients) do
    local n = client.name or ""
    if n == "basedpyright" or n == "pyright" or n == "pylsp" or n == "ruff" then
      client.settings = vim.tbl_deep_extend("force", client.settings or {}, {
        python = { pythonPath = py_path, analysis = { extraPaths = extra_paths } },
        basedpyright = {
          python = { pythonPath = py_path },
          analysis = { extraPaths = extra_paths },
        },
      })
      -- Per LSP spec, settings=null tells the server to re-fetch via
      -- workspace/configuration. Sending the settings inline doesn't always
      -- trigger basedpyright's module-resolution refresh - lspconfig's own
      -- :LspPyrightSetPythonPath command uses settings=nil for this reason.
      pcall(client.notify, client, "workspace/didChangeConfiguration", { settings = vim.NIL })
    end
  end
end

function M.start_kernel(buf, kernel_name)
  local nb = Notebook.get(buf)
  if not nb then return end
  -- Don't auto-restart if a kernel is already running for this notebook.
  -- The auto-start in M.open could otherwise run multiple times (e.g.
  -- BufReadCmd re-firing) and orphan ipykernel processes.
  if nb.kernel_started and not kernel_name then return end
  -- The notebook's own backend: its remote for a remote notebook.
  local cl = M._nb_client(nb)
  -- Auto-venv, local flavor: probe the local filesystem and pass the python
  -- directly. For REMOTE notebooks the backend does the equivalent walk-up on
  -- its own filesystem when we pass auto_venv (same .venv/venv/env/Pixi semantics).
  local python_path = nil
  local nb_lang = (nb.notebook_meta and nb.notebook_meta.language) or "python"
  -- A .venv beside a Julia or R notebook is not its kernel. Passing its python
  -- here started a Python kernel for them.
  if not kernel_name and M.config.auto_venv ~= false and not nb.alias and nb_lang == "python" then
    local nb_dir = nb.path and vim.fn.fnamemodify(nb.path, ":h") or nil
    if nb_dir then
      python_path = find_local_venv_python(nb_dir)
      if python_path then
        Log.info("auto_venv: using " .. python_path)
      end
    end
  end
  nb.kernel_starting = true
  cl:call("start_kernel", {
    session_id = nb.session_id,
    kernel_name = kernel_name,
    python_path = python_path,
    auto_venv = M.config.auto_venv ~= false,
  }, function(err, res)
    nb.kernel_starting = nil
    if err then
      nb.kernel_error = tostring(err)  -- surfaced by later "kernel not started"
      vim.notify("start_kernel: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    nb.kernel_error = nil
    nb.kernel_started = true
    vim.notify("jupynvim: kernel '" .. (res.kernel_name or "?") .. "' started", vim.log.levels.INFO)
    -- Gate on the kernel that actually started. After a picker switch it is
    -- not the language the notebook was opened with, and older backends that
    -- do not report it get a guess from the kernel name.
    local lang = (type(res.language) == "string" and res.language ~= "") and res.language:lower()
      or ((res.kernel_name or ""):lower():find("python") and "python")
      or nb_lang
    -- Auto-inject inline plotting magic for python kernels (silent, no output)
    if lang == "python" then
      cl:call("execute_silent", {
        session_id = nb.session_id,
        code = "try:\n    get_ipython().run_line_magic('matplotlib', 'inline')\nexcept Exception:\n    pass\n",
      }, function() end)
    end
    -- Tell the LSP about the kernel's interpreter so import resolution
    -- matches what `pip list` in that env reports. Local-only, since the LSP
    -- runs on the user's machine and can't introspect a remote python.
    -- Phase 6 (remote LSP relay) will be the right path for remote.
    local function sync_python(py)
      nb.kernel_python_path = py
      -- Defensive: don't try to run a python path that isn't here
      if vim.fn.executable(py) ~= 1 then return end
      local sp = vim.fn.system({ py, "-c", "import sys; print('\\n'.join(p for p in sys.path if p))" })
      local extra = {}
      if vim.v.shell_error == 0 then
        for line in sp:gmatch("[^\r\n]+") do
          if line:find("site%-packages") or line:find("dist%-packages") then
            table.insert(extra, line)
          end
        end
      end
      nb.kernel_extra_paths = extra
      vim.schedule(function() M._sync_lsp_python_path(buf, py, extra) end)
    end
    if not nb.alias and lang == "python" then
      -- argv[1] is the interpreter: ["/path/to/python", "-m", "ipykernel_launcher", ...]
      if type(res.argv) == "table" and res.argv[1] then
        sync_python(res.argv[1])
      else
        -- a backend too old to report argv
        cl:call("list_kernels", {}, function(_, kernels)
          for _, k in ipairs(kernels or {}) do
            if k.name == res.kernel_name and k.argv and k.argv[1] then
              sync_python(k.argv[1])
              return
            end
          end
        end)
      end
    end
    Render.refresh(nb, vim.fn.bufwinid(buf))
  end)
end

-- Stop and interrupt show the backend's error, as restart does: an
-- interrupt that never reached the kernel must not look like one that did.
function M.stop_kernel(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  nb.kernel_started = false
  M._release_pending(nb, true)
  local epoch = nb.epoch
  M._nb_client(nb):call("stop_kernel", { session_id = nb.session_id }, function(err)
    nb:retired(epoch)
    if err then vim.notify("stop: " .. tostring(err), vim.log.levels.ERROR) end
  end)
end

-- Executions die with the kernel: queued cells drop their waiting badge,
-- and a cell that was running is finished as failed (its stopwatch stops at
-- the kill), since the kernel that would have sent its idle is gone.
-- `retire` is set for a stop or a restart this editor asked for: the stopped
-- kernel's state events still on their way are then not applied
-- (Notebook:retire), and the caller ends that with nb:retired(nb.epoch) in
-- its request's callback.
function M._release_pending(nb, retire)
  local changed
  if retire then changed = nb:retire() else changed = nb:release_pending() end
  if changed then Render.refresh(nb, vim.fn.bufwinid(nb.buf)) end
end

-- A backend that exits (it crashed, was killed, or :JupynvimUseJob and a
-- reconnect replaced it) takes its kernels and their executions with it, and
-- no idle will come. The notebooks whose runs went through it
-- (Notebook:ran_through, called when a run is submitted) are released: once
-- over the open notebooks, and only those that changed are redrawn.
-- Compared with the client itself, not with the one registered, because the
-- replacement is already registered when the old one's exit arrives.
function M._release_client_cells(client)
  for _, nb in pairs(Notebook.all()) do
    if nb.exec_clients and nb.exec_clients[client] then
      nb.exec_clients[client] = nil
      M._release_pending(nb)
    end
  end
end

-- The backend tells when a kernel it did not stop exits by itself (it
-- crashed, the system ran out of memory, the code called exit()). The
-- notebook has no kernel from then on: its runs are released, and the next
-- start or a restart gives it a new one. Only the backend the notebook
-- belongs to is listened to, as for cell events.
function M._handle_kernel_event(p, from)
  local ev = type(p) == "table" and p.event or nil
  if type(ev) ~= "table" or ev.kind ~= "exited" then
    Log.debug("kernel_event: " .. vim.inspect(p):sub(1, 200))
    return
  end
  for _, nb in pairs(Notebook.all()) do
    if nb.session_id == p.session_id then
      local own
      if nb.alias then own = M.clients[nb.alias] else own = M.client end
      if from and own ~= from then return end
      nb.kernel_started = false
      M._release_pending(nb)
      vim.notify("jupynvim: the kernel died; :JupynvimRestart starts a new one", vim.log.levels.WARN)
      return
    end
  end
end

function M.interrupt_kernel(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._nb_client(nb):call("interrupt_kernel", { session_id = nb.session_id }, function(err)
    if err then vim.notify("interrupt: " .. tostring(err), vim.log.levels.ERROR) end
  end)
end

-- Clear outputs and execution_count from every CODE cell in the notebook.
-- Markdown cells (and their embedded images) are left untouched. Mirrors
-- `jupyter nbconvert --clear-output --inplace`.
function M.clear_outputs(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  -- the buffer is rebuilt from the cells below: bring them up to date first
  M._sync_model(nb)
  local Image = require("jupynvim.notebook.image")
  nb.image_ids = nb.image_ids or {}
  for _, c in ipairs(nb.cells) do
    if c.cell_type == "code" then
      c.outputs = {}
      c.execution_count = nil
      -- also drop the execution-timing stamp, else saved_duration_ns rebuilds
      -- the "✓ 1.6s" badge from it after the clear
      if type(c.metadata) == "table" then c.metadata.execution = nil end
      -- the badge of the last run goes; a run still on keeps its own
      nb:clear_badge(c.id)
      -- Drop only code-cell output images; markdown embedded images
      -- (keys like "<id>_md_<idx>") stay so the cell still renders them.
      for _, key in ipairs(Image.clear_outputs_for_cell(Image.output_owner(nb.buf, c.id))) do
        nb.image_ids[key] = nil
      end
    end
  end
  -- Outputs are REAL buffer lines (Notebook:to_lines emits them under each
  -- cell's source), so clearing the model is not enough: the buffer has to be
  -- rewritten or the old output text stays on screen until the next reopen.
  -- Refresh immediately so this works even against an older backend that has
  -- no clear_outputs RPC; the call below is best-effort.
  M._populate_buffer(nb, { edit = true, clear = true })
  Render.refresh(nb, vim.fn.bufwinid(buf))
  -- AFTER the repopulate: _populate_buffer resets modified, and without this
  -- :w / :wqa would skip the buffer and the clear would not reach disk.
  vim.bo[buf].modified = true
  M._nb_client(nb):call("clear_outputs", { session_id = nb.session_id }, function(err)
    if err then
      vim.schedule(function()
        vim.notify(
          "jupynvim: backend doesn't support clear_outputs yet; rebuild with `cargo build --release`",
          vim.log.levels.WARN)
      end)
    end
  end)
end

-- Clear outputs of just the cell under the cursor.
function M.clear_cell_output(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cell_id = nb:cell_at_line(lnum)
  if not cell_id then return end
  local cell = nb:get_cell(cell_id)
  if not cell or cell.cell_type ~= "code" then
    vim.notify("jupynvim: not a code cell", vim.log.levels.INFO)
    return
  end
  cell.outputs = {}
  cell.execution_count = nil
  if type(cell.metadata) == "table" then cell.metadata.execution = nil end
  nb:clear_badge(cell.id)
  nb.image_ids = nb.image_ids or {}
  for _, key in ipairs(Image.clear_outputs_for_cell(Image.output_owner(nb.buf, cell.id))) do
    nb.image_ids[key] = nil
  end
  -- Same as clear_outputs: the output text lives in the buffer, so the model
  -- edit only shows up once the buffer is rewritten.
  M._populate_buffer(nb, { edit = true, clear = true })
  Render.refresh(nb, vim.fn.bufwinid(buf))
  vim.bo[buf].modified = true   -- after the repopulate, which resets it
  M._nb_client(nb):call("clear_cell_output",
    { session_id = nb.session_id, cell_id = cell.id }, function(err)
    if err then
      vim.schedule(function()
        vim.notify(
          "jupynvim: backend doesn't support clear_cell_output yet; rebuild with `cargo build --release`",
          vim.log.levels.WARN)
      end)
    end
  end)
end

function M.restart_kernel(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  -- the backend stops the old kernel before starting the new one, so the
  -- pending executions are gone whether or not the start succeeds
  M._release_pending(nb, true)
  local epoch = nb.epoch
  M._nb_client(nb):call("restart_kernel", { session_id = nb.session_id }, function(err, res)
    nb:retired(epoch)
    if err then vim.notify("restart: " .. tostring(err), vim.log.levels.ERROR); return end
    vim.notify("jupynvim: kernel restarted", vim.log.levels.INFO)
  end)
end

-- Delete an embedded image (gif/png/jpeg) from the markdown cell under the
-- cursor. The buffer holds short placeholders like `![alt](jupynvim-img:N)`,
-- so removing the image is just a matter of dropping that line and re-syncing
-- the cell source. On save, postprocess() won't find the placeholder and
-- the original base64 data drops out of the .ipynb on disk.
function M.delete_image(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cell_id = nb:cell_at_line(lnum)
  if not cell_id then return end
  local cell = nb:get_cell(cell_id)
  if not cell or cell.cell_type ~= "markdown" then
    vim.notify("jupynvim: not a markdown cell", vim.log.levels.INFO)
    return
  end
  local Embedded = require("jupynvim.notebook.embedded")
  local imgs = Embedded.list_images(cell.id) or {}
  if #imgs == 0 then
    vim.notify("jupynvim: no embedded image in this cell", vim.log.levels.INFO)
    return
  end

  local function drop(idx)
    -- Only remove the placeholder line from the buffer / cell.source.
    -- Leave the side-table entry in place so `u` (undo) restores the line
    -- AND the image data, both. postprocess() is idempotent: if the
    -- placeholder isn't in the source on save, the data is dropped from
    -- the .ipynb; if it's there (after undo), the data is restored.
    local pat = "%!%[[^%]]*%]%(jupynvim%-img:" .. idx .. "%)\n?"
    cell.source = (cell.source or ""):gsub(pat, "", 1)
    -- markdown images are keyed per image, not by the cell id, and the id is
    -- forgotten too, so an undo that brings the line back sends it again
    pcall(require("jupynvim.notebook.image").clear_for_cell, cell.id .. "_md_" .. idx)
    if nb.image_ids then nb.image_ids[cell.id .. "_md_" .. idx] = nil end
    -- an edit, which u takes back like one, bringing the image with it
    M._populate_buffer(nb, { edit = true })
    Render.refresh(nb, vim.fn.bufwinid(buf))
    vim.bo[buf].modified = true
    vim.notify("jupynvim: deleted image " .. idx .. " (undo with `u` to restore)",
      vim.log.levels.INFO)
  end

  if #imgs == 1 then
    drop(imgs[1].idx)
    return
  end
  vim.ui.select(imgs, {
    prompt = "Delete which image?",
    format_item = function(im)
      return string.format("[%d] %s (%s)", im.idx, im.alt ~= "" and im.alt or "(no alt)", im.mime)
    end,
  }, function(choice) if choice then drop(choice.idx) end end)
end

function M.kernel_picker(buf)
  -- Route to the notebook's OWN backend (a remote notebook lists kernels on
  -- the remote, incl. its conda envs), and pass the notebook's dir so
  -- project-local venvs (.venv/venv/env) show up as picker entries.
  local nb = Notebook.get(buf)
  local cl = M._nb_client(nb)
  local dir = nb and nb.path and vim.fn.fnamemodify(nb.path, ":h") or nil
  cl:call("list_kernels", { dir = dir }, function(err, kernels)
    if err then vim.notify("list_kernels: " .. err, vim.log.levels.ERROR); return end
    vim.ui.select(kernels, {
      prompt = "Select kernel:",
      format_item = function(k) return k.display_name .. "  (" .. k.name .. ")" end,
    }, function(choice)
      if not choice then return end
      M.stop_kernel(buf)
      vim.defer_fn(function() M.start_kernel(buf, choice.name) end, 200)
    end)
  end)
end

-- Internal helper: open the given cell's output as a scratch split.
local function _has_output(cell)
  return cell and cell.cell_type == "code" and cell.outputs and #cell.outputs > 0
end

-- <C-j>: enter the current cell's output (or the NEXT cell's output if
-- the current cell has none). <C-k>: enter the PREVIOUS cell's output
-- so when the cursor is below an output region, this key enters that
-- region. From inside the scratch split, either key (or q) returns.
function M.enter_output(buf, direction)
  local nb = Notebook.get(buf)
  if not nb then return end
  local CellMode = require("jupynvim.notebook.cellmode")
  -- command mode: C-j/C-k are plain window navigation (terminal/explorer
  -- round-trips). Inside a cell: hop between the source editor and its
  -- output region, which is REAL buffer text (motions/visual/yank native).
  if CellMode.is_command(buf) then
    vim.cmd("wincmd " .. (direction == "up" and "k" or "j"))
    return
  end
  if direction == "up" then
    CellMode.focus_source(buf)
  else
    CellMode.focus_output(buf)
  end
end

-- gx on a rendered markdown link: the URL part is concealed, so resolve
-- the link under the cursor from the raw line and open it.
function M.open_link(buf)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  local l = require("jupynvim.notebook.markdown").link_at(line, col)
  if l and l.url and l.url ~= "" then
    if l.url:match("^jupynvim%-img:") then
      vim.notify("jupynvim: embedded image (<leader>nI saves it to a file)", vim.log.levels.INFO)
      return
    end
    vim.ui.open(l.url)
    local shown = #l.url > 70 and (l.url:sub(1, 70) .. "…") or l.url
    vim.notify("jupynvim: opening " .. shown, vim.log.levels.INFO)
    return
  end
  local cf = vim.fn.expand("<cfile>")
  if cf and cf ~= "" then pcall(vim.ui.open, cf) end
end

-- Open the markdown link under the MOUSE pointer. Used by the
-- <LeftRelease> mapping in command mode, where rendered markdown isn't
-- cursor-addressable (j/k jump whole cells), so a click is how links get
-- followed, like VSCode's rendered view. Returns true when a link was
-- opened so the mapping swallows that click.
function M.click_link(buf)
  local ok, mp = pcall(vim.fn.getmousepos)
  if not ok or not mp or not mp.line or mp.line == 0 then return false end
  if not mp.winid or mp.winid == 0 then return false end
  local wok, wbuf = pcall(vim.api.nvim_win_get_buf, mp.winid)
  if not wok or wbuf ~= buf then return false end
  local line = (vim.api.nvim_buf_get_lines(buf, mp.line - 1, mp.line, false))[1]
  if not line or line == "" then return false end
  -- link_at falls back to the line's first link, which absorbs the
  -- column drift that concealed URLs introduce under the mouse position
  local l = require("jupynvim.notebook.markdown").link_at(line, math.max(mp.column or 1, 1))
  if not (l and l.url and l.url ~= "") or l.url:match("^jupynvim%-img:") then
    return false
  end
  pcall(vim.ui.open, l.url)
  local shown = #l.url > 70 and (l.url:sub(1, 70) .. "…") or l.url
  vim.notify("jupynvim: opening " .. shown, vim.log.levels.INFO)
  return true
end

-- Save the current cell's image (markdown embedded or code-cell output)
-- to a file. Format inferred from image/png vs image/jpeg vs image/gif.
function M.save_image(buf, path)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cell_id = nb:cell_at_line(lnum)
  if not cell_id then return end
  local cell = nb:get_cell(cell_id)
  if not cell then return end

  -- Every image in the cell, each as { b64, mime, label }. A code cell can
  -- hold several (two plt.show() calls), so more than one asks which.
  local found = {}
  if cell.cell_type == "markdown" then
    for _, im in ipairs(require("jupynvim.notebook.embedded").list_images(cell.id) or {}) do
      found[#found + 1] = { b64 = im.b64, mime = im.mime or "image/png",
                            label = ("image %d%s"):format(im.idx, im.alt ~= "" and (": " .. im.alt) or "") }
    end
  end
  if #found == 0 then
    -- A fixed preference, raster first. pairs() order varies between runs, so
    -- an output carrying both png and svg sometimes picked the svg, which is
    -- XML rather than base64, and the decode failed.
    for _, o in ipairs(cell.outputs or {}) do
      local d = (o.output_type == "execute_result" or o.output_type == "display_data") and o.data or nil
      if d then
        for _, k in ipairs({ "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml" }) do
          if d[k] ~= nil then
            local v = type(d[k]) == "table" and table.concat(d[k], "") or d[k]
            if k ~= "image/svg+xml" then v = Image.clean_b64(v) end
            if v and v ~= "" then
              -- an output's svg is the XML itself; a data URI's is base64
              found[#found + 1] = { b64 = v, mime = k, text = k == "image/svg+xml",
                                    label = ("output image %d (%s)"):format(#found + 1, k) }
            end
            break
          end
        end
      end
    end
  end
  if #found == 0 then
    vim.notify("jupynvim: no image in this cell", vim.log.levels.WARN)
    return
  end
  if #found > 1 and not (path and path ~= "") then
    vim.ui.select(found, {
      prompt = "Save which image?",
      format_item = function(f) return f.label end,
    }, function(choice)
      if choice then M._write_image(cell, choice, nil) end
    end)
    return
  end
  M._write_image(cell, found[1], path)
end

function M._write_image(cell, img, path)
  local b64, mime = img.b64, img.mime
  local ext = ({ ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/gif"] = "gif",
           ["image/svg+xml"] = "svg", ["image/webp"] = "webp" })[mime] or "png"

  if not path or path == "" then
    local default = string.format("./jupynvim_%s.%s", cell.id:sub(1, 8), ext)
    path = vim.fn.input({ prompt = "Save image as: ", default = default, completion = "file" })
    if path == "" then return end
  end
  path = vim.fn.fnamemodify(path, ":p")

  local raw_ok, raw = true, b64
  if not img.text then raw_ok, raw = pcall(vim.base64.decode, b64) end
  if not raw_ok or not raw then
    vim.notify("jupynvim: failed to decode image", vim.log.levels.ERROR)
    return
  end
  local f = io.open(path, "wb")
  if not f then
    vim.notify("jupynvim: cannot write " .. path, vim.log.levels.ERROR)
    return
  end
  f:write(raw); f:close()
  vim.notify("jupynvim: saved " .. path, vim.log.levels.INFO)
end

-- The notebook and the cell under the cursor, its source brought up to date
-- from the buffer, which the output toggles below rebuild from the cells.
local function cursor_cell(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local cell_id = nb:cell_at_line(vim.api.nvim_win_get_cursor(0)[1])
  return nb, cell_id and nb:get_cell(cell_id) or nil
end

local function say(msg) vim.notify("jupynvim: " .. msg, vim.log.levels.INFO) end

-- Rewrites the output rows of the cells in ids (a set of cell ids) and leaves
-- 'modified' and the saved hash as they were: a buffer that matched the file
-- still does. Widget redraws (keep_clean in _queue_output_sync) use it for
-- many cells at once; redraw_view for one.
function M._sync_keep_clean(nb, ids)
  local buf = nb.buf
  local function text_hash()
    return vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end
  local clean = not vim.bo[buf].modified and nb.saved_hash == text_hash()
  M._apply_output_sync(nb, ids)
  if clean then
    nb.saved_hash = text_hash()
    vim.bo[buf].modified = false
  else
    vim.bo[buf].modified = true
  end
  -- a region this made shows its marker line until the render conceals it
  local ranges = require("jupynvim.notebook.cellmode").ranges(buf)
  for id in pairs(ids) do
    local _, i = nb:get_cell(id)
    local r = i and ranges[i]
    if r and r.out_sep then conceal_seps(nb, r.out_sep, { Notebook.OUT_SEP }) end
  end
end

-- Rewrite one cell's output rows when it is expanded, cut again, hidden or
-- shown, the way an output sync does, so the rest of the buffer and the
-- language servers see no change. The notebook is the same, so 'modified' is
-- too, and a buffer that matched the file still does in its new view.
-- Rewritten plainly, it read as changed and :q refused to quit. 'modified'
-- alone can say clean when it is not, because a repopulate resets it and
-- TextChanged sets it back only after the keys that follow, so the text has
-- to match as well.
local function redraw_view(nb, cell)
  M._sync_keep_clean(nb, { [cell.id] = true })
end

-- Show all of the output under the cursor that the cap cut, or cut it again.
-- With nothing cut there is nothing to do, and the message says so. It used
-- to say "expanded" over a plot or a short print that never changed, #37.
function M.toggle_output_expand(buf)
  local nb, cell = cursor_cell(buf)
  if not cell then return end
  if cell._output_hidden and Notebook.output_shows(cell) then
    local lhs = Keymaps.lhs_for("hide_output", M.config)
    say("output is hidden" .. (lhs and (", " .. lhs .. " shows it") or ""))
    return
  end
  local cut = Notebook.output_cut(cell)
  if not cell._output_expanded then
    if not cut then say("nothing to expand"); return end
    cell._output_expanded = true
  else
    -- once the cap cuts nothing, being expanded changes no row
    cell._output_expanded = nil
    if not cut then say("nothing to collapse"); return end
  end
  redraw_view(nb, cell)
  say(cell._output_expanded and "output expanded" or "output collapsed")
end

-- Hide the whole output under the cursor, plots included, behind one line
-- saying what it holds, or show it again, the way JupyterLab and VS Code
-- collapse an output, #37. Only the view changes, and the .ipynb keeps it all.
function M.toggle_output_hidden(buf)
  local nb, cell = cursor_cell(buf)
  if not cell then return end
  local shows = Notebook.output_shows(cell)
  if not cell._output_hidden then
    if not shows then say("nothing to hide"); return end
    cell._output_hidden = true
  else
    -- a hidden cell with nothing to show looks the same either way
    cell._output_hidden = nil
    if not shows then say("nothing to show"); return end
  end
  redraw_view(nb, cell)
  say(cell._output_hidden and "output hidden" or "output shown")
end

-- Ask how many first lines the output under the cursor shows, and show those
-- and its last few, or show `n` when given. The number stays with the cell
-- through runs and saves, and <leader>no toggles between it and every line.
function M.limit_output(buf, n)
  local nb, cell = cursor_cell(buf)
  if not cell then return end
  if cell.cell_type ~= "code" then say("not a code cell"); return end
  local function apply(text)
    text = vim.trim(tostring(text or ""))
    if text == "" then return end   -- the prompt was left empty or cancelled
    local want = tonumber(text)
    if not want or want < 1 or want % 1 ~= 0 then
      say("give a whole number of lines, like 100")
      return
    end
    cell._output_limit, cell._output_expanded, cell._output_hidden = want, nil, nil
    redraw_view(nb, cell)
    -- the first lines and the last few can cover a short output whole
    local total = Notebook.output_count(cell)
    say(Notebook.output_cut(cell) and ("output cut to its first " .. want .. " lines")
      or total == 0 and "nothing to cut yet"
      or ("nothing to cut, it has %d line%s"):format(total, total == 1 and "" or "s"))
  end
  if n then return apply(n) end
  local now = cell._output_limit or Notebook.max_output_lines
  vim.ui.input({ prompt = ("Show how many lines%s? "):format(now > 0 and (" (now " .. now .. ")") or "") },
    apply)
end

-- Compatibility shim for the old name; defaults to "down" direction.
function M.toggle_output(buf) M.enter_output(buf, "down") end

-- Jump cursor to the next or previous cell that contains an image, either as
-- a markdown embedded image or a code-cell image output. delta > 0 moves
-- forward, delta < 0 moves backward.
function M.jump_image(buf, delta)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local _, ranges = nb:to_lines()
  if #ranges == 0 then return end
  local CellMode = require("jupynvim.notebook.cellmode")
  local cur_idx = CellMode.cell_idx_at(buf, vim.api.nvim_win_get_cursor(0)[1])

  local Embedded = require("jupynvim.notebook.embedded")
  local function has_image(cell)
    if cell.cell_type == "markdown" then
      local imgs = Embedded.list_images(cell.id) or {}
      if #imgs > 0 then return true end
    end
    -- a hidden output shows no image to land on
    if cell._output_hidden then return false end
    for _, o in ipairs(cell.outputs or {}) do
      local d = (o.output_type == "execute_result" or o.output_type == "display_data") and o.data or nil
      if d and (d["image/png"] or d["image/jpeg"] or d["image/gif"]) then return true end
    end
    return false
  end

  local n = #ranges
  local step = delta >= 0 and 1 or -1
  for off = 1, n do
    local idx = cur_idx + off * step
    if idx < 1 or idx > n then break end
    local cell = nb.cells[idx]
    if cell and has_image(cell) then
      CellMode.goto_cell(buf, idx)
      return
    end
  end
  vim.notify("jupynvim: no " .. (delta >= 0 and "next" or "prev") .. " image cell",
    vim.log.levels.INFO)
end

function M.jump_cell(buf, delta)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local CellMode = require("jupynvim.notebook.cellmode")
  local cur = CellMode.cell_idx_at(buf, vim.api.nvim_win_get_cursor(0)[1])
  local target = math.max(1, math.min(cur + delta, #CellMode.ranges(buf)))
  -- ]c on the last cell stays put rather than jumping to its first line
  if target == cur then return end
  CellMode.goto_cell(buf, target)
end

function M.refresh(buf)
  local nb = Notebook.get(buf)
  if nb then Render.refresh(nb, vim.fn.bufwinid(buf)) end
end

-- ---------- setup ----------

-- Deep-merge user opts into config: nested MAPS merge recursively (so e.g.
-- terminal = { bottom_height = 12 } keeps the other terminal defaults), while
-- key-LIST arrays (explorer_keys, terminal_keys, pick_keys.*) are replaced
-- wholesale (so you set exactly the keys you want). Makes every option
-- independently overridable.
local function deep_merge(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and type(dst[k]) == "table"
       and not vim.islist(v) and not vim.islist(dst[k]) then
      dst[k] = deep_merge(vim.deepcopy(dst[k]), v)
    else
      dst[k] = v
    end
  end
  return dst
end

-- The windows that show `buf`, the current one first: where a jupynvim://
-- URI's read puts the buffer of the file it names.
local function uri_windows(buf)
  local wins = vim.api.nvim_buf_is_valid(buf) and vim.fn.win_findbuf(buf) or {}
  local cur = vim.api.nvim_get_current_win()
  for i, w in ipairs(wins) do
    if w == cur then table.insert(wins, 1, table.remove(wins, i)); break end
  end
  return wins
end

function M.setup(opts)
  M.config = deep_merge(M.config, opts or {})
  Notebook.max_output_lines = M.config.max_output_lines or 0
  Log.set_level(M.config.log_level)
  Render.setup_highlights()
  require("jupynvim.palette").setup(M.config.palette)
  -- A `:colorscheme` runs `hi clear`, wiping our groups (and the
  -- JupynvimOutputText -> Normal link). Re-establish them on every
  -- colorscheme change so output text never falls back to a stale color.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("jupynvim_colors", { clear = true }),
    callback = function() pcall(Render.setup_highlights) end,
  })
  -- Keep indent-guide plugins (snacks.indent etc.) off notebook buffers. This
  -- catches buffers already open when the plugin (re)loads and re-asserts on
  -- every notebook display, so it works even on a hot reload without reopening
  -- (M.open's call only covers fresh opens).
  vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter", "FileType" }, {
    group = vim.api.nvim_create_augroup("jupynvim_indent_guards", { clear = true }),
    callback = function(ev)
      if require("jupynvim.notebook").get(ev.buf) then
        M._disable_indent_guides(ev.buf)
        -- nolist on the notebook window: a global `set list` renders the
        -- trailing spaces of blank output lines as gray `trail` dashes.
        pcall(function() vim.wo.list = false end)
      end
    end,
  })
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if require("jupynvim.notebook").get(b) then pcall(M._disable_indent_guides, b) end
  end
  require("jupynvim.notebook.diag").setup()
  require("jupynvim.lsp").setup()
  Image.set_size({ rows = M.config.image_rows, cols = M.config.image_cols })

  -- Inside tmux, image_renderer = "kitty" (direct placement) places at the
  -- TTY's cursor coordinates and is never auto-cleaned, which surfaces as
  -- "image at bottom of screen, persists after :qa". Auto-switch to
  -- placeholder mode so users get the inline cell behavior they expect.
  -- Set JUPYNVIM_FORCE_KITTY_IN_TMUX=1 to opt out and keep direct mode.
  if M.config.image_renderer == "kitty"
      and vim.env.TMUX ~= nil and vim.env.TMUX ~= ""
      and not (vim.env.JUPYNVIM_FORCE_KITTY_IN_TMUX ~= nil
               and vim.env.JUPYNVIM_FORCE_KITTY_IN_TMUX ~= "") then
    M.config.image_renderer = "placeholder"
    vim.schedule(function()
      vim.notify(
        "jupynvim: image_renderer='kitty' is unstable in tmux (places at " ..
        "fixed screen coords, no auto-cleanup). Switching to 'placeholder' " ..
        "for inline cell rendering. Set JUPYNVIM_FORCE_KITTY_IN_TMUX=1 to " ..
        "keep direct mode.",
        vim.log.levels.INFO)
    end)
  end

  -- Decide the mode of each global dispatch key (see M._dispatch_bind). Run on
  -- User VeryLazy so it lands AFTER a distro sets its own <leader>e, otherwise
  -- we would read "you have no mapping" and claim the key for good.
  local bind_dispatch_keys = M._dispatch_bind
  local pk = M.config.pick_keys or {}
  if (M.config.explorer_keys and #M.config.explorer_keys > 0)
     or (M.config.terminal_keys and #M.config.terminal_keys > 0)
     or (M.config.terminal_right_keys and #M.config.terminal_right_keys > 0)
     or (pk.files and #pk.files > 0) or (pk.grep and #pk.grep > 0) then
    -- LazyVim registers <leader>e / <C-/> via snacks' `keys` spec, and
    -- lazy.nvim sets those at startup. We must bind AFTER that or LazyVim
    -- wins. Bind on VeryLazy AND on a 500ms timer (belt + braces) to land last.
    vim.api.nvim_create_autocmd("User", {
      pattern = "VeryLazy",
      once = true,
      callback = function() vim.defer_fn(bind_dispatch_keys, 100) end,
    })
    vim.defer_fn(bind_dispatch_keys, 500)
    bind_dispatch_keys()
  end

  -- Hijack .ipynb opens
  local group = vim.api.nvim_create_augroup("JupynvimDispatch", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = { "*.ipynb" },
    callback = function(args)
      -- Skip jupynvim:// URIs; they're handled by our dedicated URI BufReadCmd
      -- (registered below) which routes through the alias's remote backend
      -- and passes opts.alias to M.open. This pattern would otherwise call
      -- M.open with no alias and the local client, trying to run remote
      -- paths through local fs ops.
      if args.file:match("^jupynvim://") then return end
      -- BufReadCmd means user wants to read this file. If we already have a
      -- live notebook for it, treat as :e! (force reload from disk).
      local abs = vim.fn.fnamemodify(args.file, ":p")
      -- Skip if M.open is mid-flight for this path; it created the buffer
      -- itself via vim.fn.bufadd and is about to populate it. A read while
      -- it still waits on its reply is not its own: this machine's file
      -- cannot open under a name another backend is opening.
      if M._opening and M._opening[abs] then
        if M._asking[abs] then opening_elsewhere(abs, nil) end
        return
      end
      -- the buffer being read: a lookup of abs by bufnr() could take another
      -- notebook's, whose name abs matches as a file pattern
      local b = args.buf
      local prev = b > 0 and Notebook.get(b) or nil
      local force = prev ~= nil
      -- a notebook read again in place (:e!) stays on the backend it came from
      local alias = prev and prev.alias or nil
      -- :bdelete resets the buffer's b: vars and keeps its notebook, and with
      -- it the backend it came from. A read now (:edit of the path, :buffer)
      -- brings that remote notebook back, never this machine's file of the
      -- same name: say so, and, when this machine has a file there, how to
      -- open it. A read of a notebook still open (:e!) has its b: vars and
      -- says nothing; an open from the remote's side (its explorer, pickers,
      -- :JupynvimOpenRemote, a jupynvim:// URI) reads it in M.open, where the
      -- _opening guard above returns first.
      if alias and vim.b[b].jupynvim_alias == nil then
        local msg = ("jupynvim: %s is open from %s, and is reopened there."):format(prev.path, alias)
        if vim.uv.fs_stat(prev.path) then
          msg = msg .. " To open this path from this machine, close that buffer with :bwipeout first."
        end
        vim.notify(msg, vim.log.levels.INFO)
      end
      -- A reopen after :bdelete finds the old notebook's buffer-local
      -- autocmds still attached to a buffer whose options and b: vars were
      -- reset. Drop them now, before BufEnter queues one; M.open attaches a
      -- fresh set.
      if force then pcall(vim.api.nvim_del_augroup_by_name, "Jupynvim_" .. b) end
      -- Pre-populate the buffer with the on-disk file's line count of empty
      -- placeholder lines BEFORE scheduling M.open. Plugins that grep the
      -- raw .ipynb json and then call nvim_win_set_cursor on a matched line
      -- (snacks.nvim picker, telescope grep_string, etc.) fire immediately
      -- after BufReadCmd. Without placeholders the buffer is empty and the
      -- cursor set fails with "Cursor position outside buffer". M.open then
      -- overwrites with rendered cells.
      local f = io.open(abs, "r")
      if f then
        local count = 0
        for _ in f:lines() do count = count + 1 end
        f:close()
        if count > 0 then
          local lines = {}
          for _ = 1, count do lines[#lines + 1] = "" end
          pcall(vim.api.nvim_buf_set_lines, args.buf, 0, -1, false, lines)
        end
      end
      -- Until M.open succeeds this buffer holds placeholder lines, and after
      -- :bdelete its buftype is back to "". If the open then fails, a plain :w
      -- wrote those blank lines over the notebook. acwrite with no writer
      -- makes that :w an error instead, and keeps vim.lsp.enable from
      -- starting servers on the half-open buffer.
      vim.bo[args.buf].buftype = "acwrite"
      -- A notebook read again reopens by the path its backend opened, never
      -- by <afile>: after :bdelete and a :cd that name can be relative, and a
      -- remote would take it as a path under its home. Only while the buffer
      -- still names that path: after :file or :saveas the old name belongs to
      -- an unlisted alternate buffer that holds no notebook, so the buffer is
      -- read as its new name and its old session closed, as any buffer would be.
      -- That name goes as abs, made absolute here, never as <afile>: <afile> is
      -- relative when the name was typed so or lies under the current
      -- directory, the open below runs only after BufEnter, whose hooks may
      -- change the directory (as project-root plugins do), and a remote takes
      -- a relative path as one under its home. M.open finds this very buffer
      -- by abs.
      local own = prev ~= nil and vim.fn.bufexists(prev.path) == 1 and vim.fn.bufadd(prev.path) == b
      vim.schedule(function() M.open(own and prev.path or abs, { force = force, alias = alias }) end)
    end,
  })
  vim.api.nvim_create_autocmd("BufNewFile", {
    group = group,
    pattern = { "*.ipynb" },
    callback = function(args)
      -- Skip URIs (handled by the dedicated jupynvim:// autocmd).
      if args.file:match("^jupynvim://") then return end
      -- Skip if our M.open is mid-flight for this path; it creates the
      -- buffer via vim.fn.bufadd(abs), and loading it can fire BufNewFile.
      -- Re-entering M.open here would race with the in-progress one,
      -- wipe its alias tagging, and (worst) drop the remote-backend route.
      local abs = vim.fn.fnamemodify(args.file, ":p")
      if M._opening and M._opening[abs] then
        if M._asking[abs] then opening_elsewhere(abs, nil) end
        return
      end
      -- by abs, as the BufReadCmd above: the directory can change first
      vim.schedule(function() M.open(abs) end)
    end,
  })

  -- ===========================================================
  -- Remote URI scheme: jupynvim://<alias>/<path>
  --
  -- Any buffer whose name matches this scheme is fetched/saved via the
  -- alias's backend (M.client_for(alias)) using fs_read/fs_write RPCs.
  -- Works for any file type. .ipynb gets routed to M.open instead so the
  -- notebook flow takes over.
  -- ===========================================================
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = "jupynvim://*",
    callback = function(args)
      local alias, path = M._parse_uri(args.file)
      if not alias then
        vim.notify("jupynvim: invalid URI " .. args.file, vim.log.levels.ERROR)
        return
      end
      local ok, client = pcall(M.client_for, alias)
      if not ok then
        vim.notify("jupynvim: " .. tostring(client), vim.log.levels.ERROR)
        return
      end
      -- Directory (URI ends in /): open the tree explorer rooted there.
      -- Wipe the throwaway URI buffer first; the explorer makes its own.
      if path:sub(-1) == "/" then
        local dir = path:gsub("/+$", "")
        if dir == "" then dir = "/" end
        local uri_buf = args.buf
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(uri_buf) then
            pcall(vim.api.nvim_buf_delete, uri_buf, { force = true })
          end
          M.remote_browse(alias, dir)
        end)
        return
      end
      -- Notebook: hand off to the notebook open flow. The notebook flow
      -- creates its own buffer (named with the remote path), so the empty
      -- URI buffer we just created is wiped once it has opened; otherwise
      -- we get an orphan "jupynvim://..." buffer alongside the notebook.
      if path:sub(-6) == ".ipynb" then
        local uri_buf = args.buf
        vim.schedule(function()
          -- Opened in the window that shows the URI, before the URI buffer
          -- goes: deleting a shown buffer closes its window (a :vsplit of
          -- the URI), and the notebook then took the place of what the
          -- window it was split from showed. The notebook takes the URI
          -- buffer's place there, which makes that buffer the window's
          -- alternate file; the one before it is put back, so <C-^> goes
          -- back to it.
          local win = uri_windows(uri_buf)[1]
          local alt = -1
          if win then
            pcall(vim.api.nvim_set_current_win, win)
            alt = vim.fn.bufnr("#")
          end
          local oko, erro = pcall(function()
            M.use_remote(alias)
            M.open(path, { alias = alias })
          end)
          if win and vim.api.nvim_win_is_valid(win) and alt > 0 and alt ~= uri_buf
              and vim.api.nvim_buf_is_valid(alt) and vim.api.nvim_win_get_buf(win) ~= uri_buf then
            vim.api.nvim_win_call(win, function()
              if vim.fn.bufnr("#") == uri_buf then vim.fn.setreg("#", alt) end
            end)
          end
          if vim.api.nvim_buf_is_valid(uri_buf) then
            pcall(vim.api.nvim_buf_delete, uri_buf, { force = true })
          end
          if not oko then error(erro, 0) end
        end)
        return
      end
      -- One buffer per remote file: a home-relative name is the file the
      -- explorer names by its absolute path, so this buffer is read as that
      -- name (the URI the explorer would make), found if it is open already.
      local named, name_err = M._remote_name(alias, path, client)
      -- the read would wait as long again on a backend that did not answer
      if name_err == "timeout" then
        vim.notify("jupynvim: " .. alias .. " did not answer (timeout)", vim.log.levels.ERROR)
        return
      end
      if named ~= path then
        local uri_buf = args.buf
        vim.schedule(function()
          -- That buffer takes this one's place in every window showing it,
          -- before this one goes: deleting a shown buffer closes its window
          -- (a :vsplit of the URI) or leaves another buffer in it. Each
          -- window keeps its alternate file (keepalt): this buffer, which
          -- would become it, is deleted below, and <C-^> goes back to the
          -- file shown before the URI.
          local wins = uri_windows(uri_buf)
          local target = "jupynvim://" .. alias .. named
          -- an open buffer of that name is shown as it is: :edit of it
          -- would read the file again
          local tb = vim.fn.bufexists(target) == 1 and vim.fn.bufadd(target) or -1
          local oke, erre = true, nil
          if tb <= 0 then
            -- read once, in the first window (the current one when it shows
            -- this buffer), the way :edit reads any file
            if wins[1] then
              oke, erre = pcall(vim.api.nvim_win_call, wins[1], function()
                vim.cmd("keepalt edit " .. vim.fn.fnameescape(target))
              end)
            else
              oke, erre = pcall(vim.fn.bufload, vim.fn.bufadd(target))
            end
            tb = vim.fn.bufexists(target) == 1 and vim.fn.bufadd(target) or -1
          end
          if tb > 0 then
            for _, w in ipairs(wins) do
              if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) ~= tb then
                local okw, errw = pcall(vim.api.nvim_win_call, w, function()
                  vim.cmd("keepalt buffer " .. tb)
                end)
                if not okw and oke then oke, erre = false, errw end
              end
            end
          end
          if vim.api.nvim_buf_is_valid(uri_buf) and uri_buf ~= tb then
            pcall(vim.api.nvim_buf_delete, uri_buf, { force = true })
          end
          if not oke then vim.notify("jupynvim: " .. tostring(erre), vim.log.levels.ERROR) end
        end)
        return
      end
      -- Regular file: fs_read then populate the buffer.
      local err, res = client:call_sync("fs_read", { path = path }, 30000)
      local lines
      if err then
        -- The cause is the end of the backend's message ("read <path>: No
        -- such file or directory (os error 2)"); the path in front of it is
        -- text that can say anything, "is a directory" included.
        local why = tostring(err):lower()
        -- "No such file" is expected when editing a new remote file
        -- (BufReadCmd fires before the user starts typing). Treat as empty
        -- buffer rather than error so :w later creates the file.
        if why:find("no such file or directory %(os error 2%)%s*$") then
          lines = { "" }
        elseif why:find("is a directory %(os error 21%)%s*$") then
          -- a directory named without its trailing slash: browse it, as the
          -- branch above does for one named with it
          local uri_buf = args.buf
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(uri_buf) then
              pcall(vim.api.nvim_buf_delete, uri_buf, { force = true })
            end
            M.remote_browse(alias, path)
          end)
          return
        else
          vim.notify("jupynvim: fs_read failed: " .. tostring(err), vim.log.levels.ERROR)
          return
        end
      else
        local content = vim.base64.decode(res.content_b64)
        lines = vim.split(content, "\n", { plain = true })
        -- vim.split with trailing \n produces a phantom empty string; drop
        -- it so the buffer matches the file exactly.
        if #lines > 0 and lines[#lines] == "" then
          table.remove(lines, #lines)
        end
      end
      vim.api.nvim_buf_set_lines(args.buf, 0, -1, false, lines)
      vim.bo[args.buf].buftype = "acwrite"
      vim.bo[args.buf].swapfile = false  -- buffer content lives on the remote, no need for local swap
      vim.bo[args.buf].modified = false
      vim.b[args.buf].jupynvim_alias = alias
      vim.b[args.buf].jupynvim_remote_path = path
      -- Filetype detection → syntax, treesitter, ftplugin (indent etc).
      local ft = vim.filetype.match({ filename = path, buf = args.buf })
      if ft then vim.bo[args.buf].filetype = ft end
      -- Remote LSP: attach a language server running ON the remote (Phase 6).
      -- Deferred so the buffer/filetype are fully settled first.
      if ft and ft ~= "" then
        local b = args.buf
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(b) then
            pcall(function() require("jupynvim.remote.lsp").attach(b, alias, path, ft) end)
          end
        end)
      end
      -- The file often opens into a window that the dashboard/explorer left
      -- with number/signcolumn OFF; restore the user's normal display opts
      -- so a remote .py/.cpp looks like a normal buffer (line numbers etc).
      local w = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(w) == args.buf then
        vim.wo[w].number = vim.go.number
        vim.wo[w].relativenumber = vim.go.relativenumber
        vim.wo[w].signcolumn = "yes"
        vim.wo[w].cursorline = vim.go.cursorline
        vim.wo[w].foldcolumn = vim.go.foldcolumn
        vim.wo[w].winfixwidth = false
        vim.wo[w].list = vim.go.list
        vim.wo[w].wrap = vim.go.wrap
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group,
    pattern = "jupynvim://*",
    callback = function(args)
      local alias = vim.b[args.buf].jupynvim_alias
      local path = vim.b[args.buf].jupynvim_remote_path
      if not alias or not path then
        vim.notify("jupynvim: buffer missing remote metadata", vim.log.levels.ERROR)
        return
      end
      local client = M.client_for(alias)
      local lines = vim.api.nvim_buf_get_lines(args.buf, 0, -1, false)
      local content = table.concat(lines, "\n") .. "\n"
      local b64 = vim.base64.encode(content)
      local err, _ = client:call_sync("fs_write",
        { path = path, content_b64 = b64 }, 30000)
      if err then
        vim.notify("jupynvim: fs_write failed: " .. tostring(err), vim.log.levels.ERROR)
        return
      end
      vim.bo[args.buf].modified = false
      vim.notify(string.format("written %d lines to %s:%s", #lines, alias, path),
                 vim.log.levels.INFO)
    end,
  })

  -- Guard: Neovim 0.11's vim.lsp auto-enable may try to attach the user's
  -- LOCAL language servers to a jupynvim:// buffer (same filetype). Those
  -- can't read the remote file and would duplicate our relay. Detach any
  -- non-jupynvim client from a jupynvim:// buffer; our relay clients are
  -- named "jupynvim:..." and are kept.
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      local name = vim.api.nvim_buf_get_name(args.buf)
      if not name:match("^jupynvim://") then return end
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if client and not client.name:match("^jupynvim:") then
        pcall(vim.lsp.buf_detach_client, args.buf, args.data.client_id)
      end
    end,
  })

  -- Remote FILE buffers (not the explorer tree / dashboard) should look like
  -- normal editable files: restore the window's display options every time the
  -- buffer is shown. BufWinEnter is the reliable place (the BufReadCmd reset
  -- can run before the window actually displays the buffer, and the file often
  -- lands in a window the dashboard/explorer left with number/signcolumn off).
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    pattern = "jupynvim://*",
    callback = function(args)
      if vim.b[args.buf].jupynvim_browser or vim.b[args.buf].jupynvim_dashboard then return end
      local w = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(w) ~= args.buf then return end
      vim.wo[w].number = vim.go.number
      vim.wo[w].relativenumber = vim.go.relativenumber
      vim.wo[w].signcolumn = "yes"
      vim.wo[w].cursorline = vim.go.cursorline
      vim.wo[w].foldcolumn = vim.go.foldcolumn
      vim.wo[w].winfixwidth = false
      vim.wo[w].wrap = vim.go.wrap
      vim.wo[w].list = vim.go.list
    end,
  })

  -- The :Jupynvim* commands are registered from their own module.
  require("jupynvim.backend.commands").install(M, Image)
end

return M
