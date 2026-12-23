-- jupynvim: VSCode-style Jupyter notebook editing in Neovim.
--
-- Usage (lazy.nvim-style):
--   require("jupynvim").setup({ core_path = "/path/to/jupynvim-core" })
--
-- Or just call setup({}); it'll auto-detect the binary in this repo.

local M = {}

local Notebook = require("jupynvim.notebook")
local Render   = require("jupynvim.notebook.render")
local Frame    = require("jupynvim.notebook.frame")
local RPC      = require("jupynvim.rpc")
local Keymaps  = require("jupynvim.notebook.keymaps")
local Image    = require("jupynvim.notebook.image")
local Notice   = require("jupynvim.notebook.notice")
local Log      = require("jupynvim.log")
local OT       = require("jupynvim.notebook.outtext")

-- The kernel API (jupynvim.api), when it is loaded, is told what happens to a
-- notebook's kernel that no note from the backend says: the notebook's
-- session closed under it (:e!), a start or a restart that failed.
local function api_tell(what, ...)
  local api = package.loaded["jupynvim.api.kernel"]
  local fn = api and api[what]
  if not fn then return end
  local ok, err = pcall(fn, ...)
  if not ok then Log.warn("jupynvim.api: " .. what .. ": " .. tostring(err)) end
end

-- The local backend, shared by every local notebook. A remote notebook's
-- backend is M.clients[alias]; per-notebook requests go through
-- M._nb_client(nb) or M._live_client(nb), never through this.
M.client = nil
M.config = {
  core_path = nil,
  -- When jupynvim-core is missing, or older than the plugin because an update
  -- skipped the install hook, download the matching release prebuilt the
  -- first time a notebook opens. false only reports it; :JupynvimInstall
  -- installs by hand. A remote connect then fetches and uploads no release
  -- either: dev_core and local_core still upload your own build.
  auto_install = true,
  python = nil,
  log_level = "info",
  -- "placeholder": real image via Kitty Unicode placeholder protocol
  --              (Ghostty 1.3.1+ supports it; image stays anchored to cell)
  -- "kitty":       real image via direct placement (lives at fixed screen coords)
  -- "text":        half blocks in the terminal's colors, chosen on its own on a
  --              terminal other than kitty and Ghostty ("chafa" is accepted as its old name)
  image_renderer = "placeholder",
  -- Optional caps on an inline image's size in terminal cells (rows x cols).
  -- Default: none. An image shows at its natural size, scaled down to fit the
  -- window's text width (and at most 297 rows); a number caps it further.
  image_rows = nil,
  image_cols = nil,
  -- CSS pixels to device pixels for images: "auto" asks macOS for the scale
  -- of the terminal's display (elsewhere 1); a number sets it.
  image_scale = "auto",
  -- The terminal's image memory in MB; nil takes the terminal's default.
  image_memory_mb = nil,
  -- Fonts for SVG images: the library ships Noto Sans, Noto Sans Mono and Liberation Serif (used where the machine
  -- has no face of the kind) and the Noto Sans faces of Arabic and Hebrew; text in Chinese, Japanese, Korean, emoji
  -- and the Indic, South East Asian, Georgian, Armenian and Ethiopic scripts needs a face, and a machine with none
  -- draws boxes. true downloads the face the first time an SVG needs it (one file of 20 KB to 16 MB, checked
  -- against a pinned SHA-256, kept in stdpath("data")/jupynvim/fonts); false never downloads anything.
  fetch_fonts = true,
  -- Per-action keymap overrides. Each value is a string (replace the lhs), a
  -- table { lhs = ..., mode = ... }, or `false` (disable). See
  -- lua/jupynvim/notebook/keymaps.lua for the full default list. nil/missing
  -- leaves the default in place.
  keymaps = {},
  -- Turn off every default keybinding. The actions named in `keymaps` above
  -- are still bound, so true starts from no keys and adds only yours.
  disable_default_keymaps = false,
  -- Auto-detect a `.venv` (or `venv`, `env`, or Pixi's default env,
  -- `.pixi/envs/default`) next to the notebook or in any parent directory and
  -- use its python as the kernel interpreter. Bypasses needing to
  -- `ipykernel install --user` in every uv/poetry/pdm/pixi project. A Pixi env
  -- is used when there is no venv beside it and ipykernel is installed in it.
  -- Set false to keep the old behavior of using only registered kernelspecs.
  auto_venv = true,
  -- LSP server names that should NOT attach to jupynvim buffers. Empty
  -- by default: every server the user's configuration names for the
  -- notebook's language attaches, each shown the notebook in the form it
  -- understands (lsp/bridge.lua: the code view, or the LSP notebook protocol
  -- for a server that supports it). Name a server here only when it should
  -- stay off notebooks; it still attaches to ordinary files.
  lsp_blocklist = {},
  -- How long, in milliseconds, a Julia or R notebook's language servers wait
  -- for the kernel's own Julia or R to say which project and libraries the
  -- kernel has (lsp/env.lua). A probe that runs longer is stopped and the
  -- server starts without them (one warning in the log). Raise it where a first
  -- start of Julia or R is slow, a network home or a cluster's module for
  -- example. A number of at least 1, a fraction dropped; any other value is
  -- refused: the default stays and :checkhealth jupynvim says why.
  lsp_env_timeout_ms = 10000,
  -- Named remote profiles for :JupynvimOpenRemote. Each entry maps an alias
  -- (used as `alias:relative/path` in the command) to a connection spec.
  -- Example:
  --   remote = {
  --     mycluster = {
  --       host = "user@cluster.example.edu",
  --       core_path = "~/.local/bin/jupynvim-core",
  --       -- ssh_args = { "-J", "jumpbox" },  -- optional ProxyJump etc
  --       -- dev_core = true,  -- upload your own build, not the signed release
  --       -- local_core = "~/builds/jupynvim-core",  -- or upload the binary at this path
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
  -- inside Neovim, never on the UI thread. It is optional: the editor works
  -- without it, and of the images only PNG shows. enabled = false never loads
  -- it; native = false is the same. path = "<file>" loads a library you
  -- built instead of the one in core/target/release, next to jupynvim-core;
  -- ~ and $VARS in it are expanded, and a relative path is taken from the
  -- current directory when the library first loads. workers = 0 picks one
  -- less than the CPU count, at least 1 and at most 4; workers = N runs N
  -- threads, 1 to 64 (a larger N runs 64). In the environment,
  -- JUPYNVIM_NATIVE=off turns it off and JUPYNVIM_NATIVE=<file> loads that
  -- file, even with enabled = false.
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
  -- The offscreen web engine renders HTML to pixels for the outputs and
  -- widgets that need a browser. It runs in a helper process, jupynvim-web,
  -- built next to jupynvim-core, and needs the in-process library above.
  -- Nothing starts until the first render; the helper stops after idle_exit
  -- seconds with nothing to do (0 never). enabled = false never starts it;
  -- web = false is the same. engine = "auto" picks the system WebKit
  -- (WKWebView on macOS, WebKitGTK on a Linux desktop), else headless
  -- Chrome; "webkit" or "chrome" asks for that one only. path = "<file>"
  -- runs a helper you built instead of the one in core/target/release; ~
  -- and $VARS in it are expanded, and a relative path is taken from the
  -- current directory. chrome = "<file>" (or a list of them) names a
  -- Chrome, Chromium, Edge or Brave to try first. cache_mb bounds the
  -- rendered frames kept in memory (the same render again is served from
  -- there), max_fps the frames a second a live view sends (1 to 240),
  -- render_views the pages rendered at once (1 to 8). network = true lets
  -- static renders load from the network; live views may unless told not
  -- to. In the environment, JUPYNVIM_WEB=off turns it off and
  -- JUPYNVIM_WEB=<file> runs that helper, even with enabled = false;
  -- JUPYNVIM_WEB_ENGINE overrides engine, JUPYNVIM_CHROME names the first
  -- Chrome to try, and JUPYNVIM_WEB_LOG=debug logs more to
  -- stdpath("cache")/jupynvim/web.log. :JupynvimWeb status shows its state,
  -- :JupynvimWeb stop stops it, :checkhealth jupynvim checks it. Where no
  -- engine of the system's runs, :JupynvimWeb install fetches Google's
  -- headless Chrome (a pinned build, SHA-256 checked) into
  -- stdpath("data")/jupynvim; nothing else ever downloads a browser.
  web = {
    enabled = true,
    engine = "auto",
    path = nil,
    chrome = nil,
    idle_exit = 600,
    cache_mb = 96,
    max_fps = 30,
    network = false,
    render_views = 2,
    -- Linux: render inside the browser's sandbox. false renders without it
    -- on hosts that forbid it (an engine exploit in an untrusted notebook's
    -- HTML would then run as you without the browser's isolation).
    sandbox = true,
  },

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

-- Backend loss and recovery: detect an exit, respawn, restore every notebook
-- bound to the dead backend from the editor's own copy, restart its kernel.
require("jupynvim.backend.recover").install(M)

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

-- M._remote_name for an open that must not wait: the lookup of the home is
-- a request answered later, with the same wait a remote request gets
-- (M._remote_open_timeout_ms), and cb(named, err) is called with what
-- M._remote_name would return. One lookup is in flight per alias: a name
-- asked while it runs waits for the same answer.
M._remote_open_timeout_ms = 30000
local home_waiters = {}
function M._remote_name_async(alias, p, cl, cb)
  if not alias then return cb(p) end
  p = clean_remote(p)
  if not M._is_home_relative(p) or M._remote_homes[alias] ~= nil then
    return cb(M._remote_expand(alias, p))
  end
  local function deliver(err) cb(M._remote_expand(alias, p), err) end
  local waiters = home_waiters[alias]
  if waiters then
    waiters[#waiters + 1] = deliver
    return
  end
  waiters = { deliver }
  home_waiters[alias] = waiters
  local done = false
  local timer = vim.uv.new_timer()
  local function finish(err)
    if done then return end
    done = true
    timer:stop()
    timer:close()
    home_waiters[alias] = nil
    for _, f in ipairs(waiters) do f(err) end
  end
  timer:start(M._remote_open_timeout_ms, 0, vim.schedule_wrap(function() finish("timeout") end))
  cl:call("fs_stat", { path = "/~" }, function(err, res)
    if done then return end
    if not err then
      M._note_remote_home(alias, type(res) == "table" and res.path or nil)
      if M._remote_homes[alias] == nil then M._remote_homes[alias] = false end
    end
    finish(err)
  end)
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

-- Rewrite of cells' output REGIONS (real buffer lines) after kernel events, in the
-- buffer's next frame (notebook/frame.lua): at most one per 33 ms, every cell asked
-- for meanwhile in it. Bottom-up so line numbers stay valid across edits.
-- opts.keep_clean: the sync changes a view of the notebook, not its text (a
-- widget redraw), so a buffer that was clean stays clean. A frame holds
-- keep_clean only while every request in it asked for that.
function M._queue_output_sync(buf, nb, cell_id, opts)
  Frame.request(nb, { sync = cell_id, keep_clean = opts and opts.keep_clean })
end

-- Is an output sync of buf queued and not run yet?
function M._output_sync_pending(buf)
  return Frame.sync_pending(buf)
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
          -- the buffer now holds these rows, whatever the model says next
          Notebook._shown_set(cell)
        end
      end
    end)
  end)
  M._record_boundaries(nb, not join and before or nil, { chained = chained })
  vim.bo[buf].modifiable = not CellMode.is_command(buf) and was_modifiable or false
  if not CellMode.is_command(buf) then vim.bo[buf].modifiable = true end
  -- The records of the rows just written are being built by the pool (the output event
  -- started them). Give them a moment, so the colors are there in the first redraw
  -- rather than one redraw later; what is not done by then arrives and redraws the window.
  OT.await(8)
  Render.refresh(nb, vim.fn.bufwinid(buf))
  -- The cells are built: the tombstones of widgets closed while no cell showed them can
  -- go, unless a queued sync still has cells to build.
  require("jupynvim.notebook.widgets").sweep(nb.session_id, M._output_sync_pending(buf))
end

-- the notebook of a session, as the backend `from` speaks for it; nil and why
-- ("unknown" or "foreign") otherwise. Only the notebook's own backend is
-- listened to.
local function owned_nb(p, from)
  for buf, nb in pairs(Notebook.all()) do
    if nb.session_id == p.session_id then
      -- Compared with the client registered for its backend. A backend that
      -- exited has left routing by then (on_gone, in the exit callback, so
      -- that nothing asks the dead one for anything), while what it wrote
      -- before it exited is still being read and handled (rpc.lua, M.spawn):
      -- those events are the notebook's own as long as its session lives on
      -- that backend (nb.client, until a restore moves it to another one).
      -- Session ids are a backend's own, so one from any other is foreign.
      local own
      if nb.alias then own = M.clients[nb.alias] else own = M.client end
      if from and own ~= from and not (from.dead and nb.client == from) then return nil, "foreign" end
      return nb, buf
    end
  end
  return nil, "unknown"
end
M._owned_nb = owned_nb

-- `from` is the backend the event came from (nil when a caller hands one in
-- directly). Only the notebook's own backend speaks for it.
function M._handle_cell_event(p, from)
  if not p or not p.session_id then
    Log.warn("cell_event missing session_id: " .. vim.inspect(p):sub(1, 200))
    return
  end
  Log.debug("cell_event cell=" .. tostring(p.cell_id) .. " kind=" .. tostring(p.event and p.event.kind))
  local nb, why = owned_nb(p, from)
  if not nb then
    if why == "foreign" then
      Log.warn("cell_event for session " .. tostring(p.session_id) .. " from a backend it does not belong to; dropped")
    else
      Log.warn("no buf for session " .. tostring(p.session_id))
    end
    return
  end
  -- The model takes the event at once; what it shows is the frame's, one
  -- request per event (notebook/frame.lua).
  local changed = nb:apply_cell_event(p.cell_id, p.event or {})
  -- Being read again: the model has the event, and the buffer, which holds
  -- placeholder lines, is drawn by whatever ends the read.
  if nb.reloading then return end
  -- Output events change cell.outputs but not buffer TEXT, so vim's
  -- "modified" flag stays false. That's why :wqa was a no-op after
  -- running a cell - vim skipped :w because the buffer looked
  -- unchanged. Mark modified so :w / :wqa trigger BufWriteCmd.
  local ek = p.event and p.event.kind
  local touched
  if ek == "execute_input" or ek == "stream" or ek == "execute_result"
     or ek == "display_data" or ek == "error" or ek == "clear_output" then
    touched = p.cell_id
  elseif ek == "update_display_data" and changed and #changed > 0 then
    touched = changed
  end
  -- touched: the cell's records are started on its new text in the frame, and its
  -- output rows rewritten there. Images are transmitted by the render the output
  -- sync triggers, one per output. A second, eager transmit here used to write
  -- every new image into the cell's single slot while the render wrote the first
  -- one back, and which plot survived came down to timing (#34).
  Frame.request(nb, { modified = touched ~= nil, prefetch = touched, sync = touched, render = true })
  -- an output with a picture: the picture is asked for now, not by the frame's
  -- render, so that it is made while the frame waits (render.lua request_images)
  if (ek == "display_data" or ek == "execute_result") and type(p.event.data) == "table"
      and Image.first_image(p.event.data) then
    local cell = nb:get_cell(p.cell_id)
    if cell then
      local ok, err = pcall(Render.request_images, nb, cell)
      if not ok then Log.warn("request_images: " .. tostring(err)) end
    end
  end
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

-- Wipe undo history. BufReadCmd pre-populates the buffer with one empty
-- placeholder line per on-disk json line so plugins like snacks picker
-- can call nvim_win_set_cursor without "Cursor position outside buffer"
-- errors. _populate_buffer then replaces those placeholders with the
-- rendered cells. Both writes land in the undo history, so a fresh `u`
-- after open jumps back to a buffer of N empty lines under one giant
-- "Markdown" cell. Clearing undolevels (then restoring) discards the
-- pre-edit history without affecting future edits.
local function wipe_undo(buf)
  local prev = vim.bo[buf].undolevels
  -- Force modifiable for the edit below: after :bd + reopen the reused
  -- buffer can come back with 'modifiable' off (cellmode leaves it off in
  -- command mode), and it would throw.
  local prev_mod = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  vim.bo[buf].undolevels = -1
  -- Any edit under undolevels = -1 drops the history, and this one inserts
  -- no lines. Not :normal! a<BS><Esc>, the recipe of :help clear-undo:
  -- leaving Insert clears the message row, and with it any notice that
  -- came during the open (the background library install's). Not a line
  -- written back over itself: that moves every extmark on the line.
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, {})
  vim.bo[buf].undolevels = prev
  vim.bo[buf].modifiable = prev_mod
  -- The edit bumps `modified` even though the buffer text is unchanged.
  -- Reset it so :q doesn't prompt to save on a freshly-opened file the user
  -- hasn't actually edited.
  vim.bo[buf].modified = false
end

-- Enable persistent undo so `u` works across nvim sessions. The undo file
-- is keyed by the .ipynb absolute path; cell ids in the file are stable
-- across opens, so replaying undo entries through replace_cells matches
-- cells correctly. Vim's normal-load path auto-reads the undo file, but
-- our BufReadCmd hijack bypasses that, so we rundo manually here.
local function read_undo(buf, uf)
  vim.bo[buf].undofile = true
  vim.api.nvim_buf_call(buf, function()
    if uf ~= "" and vim.fn.filereadable(uf) == 1 then
      pcall(vim.cmd, "silent! rundo " .. vim.fn.fnameescape(uf))
    end
  end)
end

-- ---------- the placeholder of a remote open ----------
--
-- A remote open never waits: the notebook's own buffer, named by its remote
-- path, is on screen at once with one line saying what is being opened, and
-- the backend's answer fills it. <C-c> in it, or wiping it, stops the open.
-- Until the home of the remote is known, a path relative to it ("~/x") has no
-- name yet, and a scratch buffer stands in; the named one takes its place.

-- abs -> the open waiting on its answer: { buf, abs, alias, opts, state, ... }
-- state: "waiting", then "done", "cancelled" or "failed" (a timeout is a
-- failure); an answer that comes in any state but "waiting" is closed
M._open_ctx = M._open_ctx or {}
-- the opens that are learning the name of their path (open_unnamed), each
-- until it goes on under that name or ends
M._unnamed_opens = M._unnamed_opens or {}

local function opening_text(alias, name)
  return "  Opening " .. alias .. ":" .. name .. " ...  (<C-c> stops)"
end

-- The marks of a placeholder, taken off: the key, the autocommands, the flag.
local function clear_placeholder_marks(buf)
  pcall(vim.api.nvim_del_augroup_by_name, "Jupynvim_opening_" .. buf)
  pcall(vim.keymap.del, "n", "<C-c>", { buffer = buf })
  pcall(function() vim.b[buf].jupynvim_opening = nil end)
end

-- The alternate file of window `w` (-1 for none).
local function window_alt(w)
  local ok, alt = pcall(vim.api.nvim_win_call, w, function() return vim.fn.bufnr("#") end)
  return ok and alt or -1
end

-- `alt` made the alternate file of window `w` again, while both are there.
-- Showing a buffer in a window makes the one it showed the window's
-- alternate file, and so does a rename (the old name). The swaps an open
-- makes beyond the first (the named placeholder over the scratch one, the
-- window's own buffer back when the open ends with no notebook) and the
-- rename of a placeholder are not the user's: each window keeps the
-- alternate file an open that waited for its answer left it.
local function set_window_alt(w, alt)
  if not (alt and alt > 0 and vim.api.nvim_buf_is_valid(alt) and vim.api.nvim_win_is_valid(w)) then return end
  if vim.api.nvim_win_get_buf(w) == alt or window_alt(w) == alt then return end
  pcall(vim.api.nvim_win_call, w, function() vim.fn.setreg("#", alt) end)
end

-- Windows that show `buf`, each with what it showed before the placeholder
-- took its place (ctx.prev[win]) and its alternate file then (ctx.alt[win]):
-- both put back when the open ends with no notebook.
local function remember_windows(ctx, wins)
  ctx.prev = ctx.prev or {}
  ctx.alt = ctx.alt or {}
  for _, w in ipairs(wins) do
    local shown = vim.api.nvim_win_get_buf(w)
    if shown ~= ctx.buf and ctx.prev[w] == nil then
      ctx.prev[w] = shown
      ctx.alt[w] = window_alt(w)
    end
  end
end

-- The open ended with no notebook: windows showing the placeholder get back
-- what they showed, and the placeholder is wiped. It holds only placeholder
-- text, and a remote path left as a buffer would be read as a local file by
-- :edit.
local function discard_placeholder(ctx, later)
  local buf = ctx.buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  clear_placeholder_marks(buf)
  local function wipe()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
      local back = ctx.prev and ctx.prev[w]
      if back and back ~= buf and vim.api.nvim_buf_is_valid(back) then
        -- the swap back made the placeholder the alternate file: the one
        -- the window had before the open is put back with its buffer
        if pcall(vim.api.nvim_win_set_buf, w, back) then set_window_alt(w, ctx.alt and ctx.alt[w]) end
      end
    end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  if later then vim.schedule(wipe) else wipe() end
end

-- The wait is over, whichever way: the timer, the request's marks, the name.
local function end_wait(ctx)
  if ctx.timer then
    pcall(function() ctx.timer:stop(); ctx.timer:close() end)
    ctx.timer = nil
  end
  if M._open_ctx[ctx.abs] == ctx then M._open_ctx[ctx.abs] = nil end
  M._asking[ctx.abs] = nil
end

-- The open ended with no notebook. A notebook it was to replace (a read of
-- its buffer, :e!) stays: the buffer gets it back (M._put_back), as after a
-- local read that fails. Otherwise the placeholder goes. `later`: from an
-- autocommand of the buffer (its wipe), so the work waits for the next turn.
local function end_without_notebook(ctx, later)
  local old = ctx.replaced
  if old and Notebook.get(old.buf) == old then
    if ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf) then clear_placeholder_marks(ctx.buf) end
    local function back()
      if Notebook.get(old.buf) == old then M._put_back(old) end
    end
    if later then vim.schedule(back) else back() end
    return
  end
  discard_placeholder(ctx, later)
end

-- Whether a remote open that waits for its answer is to replace notebook `nb`
-- (a read of its buffer): that read does not put it back when M.open returns,
-- the open does when it ends with no notebook.
function M._open_replacing(nb)
  for _, ctx in pairs(M._open_ctx) do
    if ctx.replaced == nb and ctx.state == "waiting" then return true end
  end
  return false
end

-- The open failed (or timed out): the placeholder goes, or the notebook it
-- was to replace comes back, and then `say()` says what failed.
local function fail_open(ctx, say)
  if ctx.state ~= "waiting" then return end
  ctx.state = "failed"
  end_wait(ctx)
  done_opening(ctx.abs)
  end_without_notebook(ctx)
  say()
end

-- <C-c> on the placeholder, or its wipe: the open stops. A reply that comes
-- later closes its session and does nothing else.
function M._cancel_open(abs, from_event)
  local ctx = M._open_ctx[abs]
  if not ctx or ctx.state ~= "waiting" then return end
  ctx.state = "cancelled"
  end_wait(ctx)
  done_opening(abs)
  vim.notify(("jupynvim: stopped opening %s:%s"):format(ctx.alias, abs), vim.log.levels.INFO)
  end_without_notebook(ctx, from_event)
end

-- The open's answer. An open that was stopped or timed out has nobody: the
-- session it made is closed, and what the backend told of it is dropped.
local function on_open_reply(ctx, err, result)
  local sid = type(result) == "table" and result.session_id
  if ctx.state ~= "waiting" then
    if not err and type(sid) == "string" and ctx.cl then M._close_session(ctx.cl, sid) end
    return
  end
  if not err and type(sid) ~= "string" then err = "no session in the backend's answer" end
  if err then
    -- The backend answered that it cannot read the file (a bad merge, say).
    -- What the file holds is in no notebook now, so the one that stays must
    -- not write over it unasked (BufWriteCmd). A backend that went away or
    -- did not answer says nothing about the file.
    if ctx.replaced and ctx.cl and ctx.cl.job and err ~= "timeout" then ctx.replaced.unread_file = true end
    return fail_open(ctx, function()
      M._call_failed(ctx.alias, "open", err, ctx.cl, { line = "jupynvim open failed: " .. tostring(err) })
    end)
  end
  ctx.state = "done"
  end_wait(ctx)
  local buf = ctx.buf
  clear_placeholder_marks(buf)
  vim.bo[buf].modifiable = true
  local ok, ferr = pcall(M._finish_open, ctx, result)
  if not ok then
    -- the notebook was half built: nothing of it stays, the session goes
    done_opening(ctx.abs)
    pcall(M._close_session, ctx.cl, sid)
    pcall(Notebook.remove, buf)
    ctx.state = "failed"
    discard_placeholder(ctx)
    M._call_failed(ctx.alias, "open", ferr, ctx.cl, { line = "jupynvim open failed: " .. tostring(ferr) })
  end
end

-- The placeholder of an open whose name is known: the notebook's own buffer,
-- shown in `wins` (the current window when none is given), redrawn.
local function show_placeholder(ctx, wins)
  local abs, buf = ctx.abs, nil
  buf = vim.fn.bufadd(abs)
  ctx.buf = buf
  -- a buffer that held a notebook (a reopen) starts over: its marks, its
  -- autocommands, its text
  vim.api.nvim_buf_clear_namespace(buf, -1, 0, -1)
  pcall(vim.api.nvim_del_augroup_by_name, "Jupynvim_" .. buf)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].modifiable = true
  local prev = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { opening_text(ctx.alias, abs) })
  vim.bo[buf].undolevels = prev
  vim.bo[buf].modified = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].buflisted = true
  vim.b[buf].jupynvim_opening = true
  vim.keymap.set("n", "<C-c>", function() M._cancel_open(abs) end,
    { buffer = buf, nowait = true, silent = true, desc = "jupynvim: stop opening" })
  local group = vim.api.nvim_create_augroup("Jupynvim_opening_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group, buffer = buf,
    callback = function() M._cancel_open(abs, true) end,
  })
  if wins and #wins == 0 then
    -- no window shows what the open began in (the user went elsewhere): the
    -- notebook is shown where the user is when it is there
  elseif wins then
    -- the named placeholder over the scratch one: the window's alternate
    -- file stays the one the scratch placeholder's swap gave it
    remember_windows(ctx, wins)
    for _, w in ipairs(wins) do
      local alt = window_alt(w)
      if pcall(vim.api.nvim_win_set_buf, w, buf) then set_window_alt(w, alt) end
    end
  else
    remember_windows(ctx, { vim.api.nvim_get_current_win() })
    vim.api.nvim_set_current_buf(buf)
  end
  pcall(vim.cmd, "redraw")
  return buf
end

-- The request of a remote open, once its placeholder is up: the backend (its
-- binary verified without a wait on first use), then `open`, with the wait a
-- remote request gets.
local function request_open(ctx, start)
  M._open_ctx[ctx.abs] = ctx
  M._asking[ctx.abs] = true
  M.client_for_async(ctx.alias, function(cl, err)
    if ctx.state ~= "waiting" then return end
    -- a backend that cannot be had is a setup problem with a fix to point
    -- at, not a stack trace out of a callback
    if not cl then return fail_open(ctx, function() M._core_failed(err) end) end
    ctx.cl = cl
    local timer = vim.uv.new_timer()
    ctx.timer = timer
    -- an answer that comes after is closed (on_open_reply)
    timer:start(M._remote_open_timeout_ms, 0, vim.schedule_wrap(function()
      fail_open(ctx, function()
        M._call_failed(ctx.alias, "open", "timeout", ctx.cl, { line = "jupynvim open failed: timeout" })
      end)
    end))
    cl:call("open", { path = ctx.abs, start_kernel = start, stand_ins = true }, function(rerr, result)
      on_open_reply(ctx, rerr, result)
    end)
  end)
end

-- The open of a path relative to the remote's home, whose home is not known:
-- a scratch buffer says so while the backend is reached and asked, then the
-- open goes on under the name it learned, in the windows that show it.
local function open_unnamed(opts, alias, p)
  local win = vim.api.nvim_get_current_win()
  local tbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[tbuf].buftype = "nofile"
  vim.bo[tbuf].bufhidden = "wipe"
  vim.bo[tbuf].swapfile = false
  vim.api.nvim_buf_set_lines(tbuf, 0, -1, false, { opening_text(alias, p) })
  vim.bo[tbuf].modifiable = false
  vim.b[tbuf].jupynvim_opening = true
  local tr = { buf = tbuf, alias = alias, abs = p, state = "waiting" }
  M._unnamed_opens[tr] = true
  remember_windows(tr, { win })
  vim.keymap.set("n", "<C-c>", function()
    if tr.state ~= "waiting" then return end
    tr.state = "cancelled"
    M._unnamed_opens[tr] = nil
    vim.notify(("jupynvim: stopped opening %s:%s"):format(alias, p), vim.log.levels.INFO)
    discard_placeholder(tr)
  end, { buffer = tbuf, nowait = true, silent = true, desc = "jupynvim: stop opening" })
  -- Only <C-c> stops this open. The buffer is wiped when the window shows
  -- something else (the user went on, or another open took the window); the
  -- open goes on under its name and its notebook is shown where the user is.
  vim.api.nvim_win_set_buf(win, tbuf)
  pcall(vim.cmd, "redraw")
  -- the open ends with no notebook; `say()` then says why
  local function stop(say)
    if tr.state ~= "waiting" then return end
    tr.state = "failed"
    M._unnamed_opens[tr] = nil
    discard_placeholder(tr)
    if say then say() end
  end
  M.client_for_async(alias, function(cl, err)
    if tr.state ~= "waiting" then return end
    -- a backend that cannot be had is a setup problem with a fix to point at
    -- (connect.lua _core_failed)
    if not cl then return stop(function() M._core_failed(err) end) end
    M._remote_name_async(alias, p, cl, function(named, nerr)
      if tr.state ~= "waiting" then return end
      -- the backend did not answer the home lookup in the whole wait a remote
      -- open gets. The open would wait as long again: one open waits once.
      if nerr == "timeout" then
        return stop(function() vim.notify("jupynvim open failed: timeout", vim.log.levels.ERROR) end)
      end
      -- The backend went away before it answered (one that could not start):
      -- the open fails with that call's error, said as any failed call's is
      -- (M._call_failed: a line the start said already is not said again).
      -- Asking again would start one more backend that cannot start.
      if nerr and (cl.dead or not cl.job) then
        return stop(function()
          M._call_failed(alias, "open", nerr, cl, { line = "jupynvim open failed: " .. tostring(nerr) })
        end)
      end
      tr.state = "named"
      M._unnamed_opens[tr] = nil
      M._open_named(opts, alias, named, tr)
    end)
  end)
  return tbuf
end

-- One buffer per name: the buffer an earlier open of `abs` made, found by
-- the whole name (bufnr reads it as a pattern, bufexists and bufadd never do).
local function buffer_named(abs)
  return vim.fn.bufexists(abs) == 1 and vim.fn.bufadd(abs) or -1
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
  if alias then
    abs, path_err = M._remote_path(path)
    if not abs then
      vim.notify("jupynvim: " .. path_err, vim.log.levels.ERROR)
      return nil
    end
    -- One name per file: a home-relative path is spelled out as the backend
    -- spells it, so the lookup below meets the explorer's absolute name.
    -- Learning the home takes the backend, so it is asked without a wait.
    abs = clean_remote(abs)
    if M._is_home_relative(abs) and M._remote_homes[alias] == nil then
      return open_unnamed(opts, alias, abs)
    end
    abs = M._remote_expand(alias, abs)
  else
    abs = vim.fn.fnamemodify(path, ":p")
  end
  return M._open_named(opts, alias, abs)
end

-- The open of a notebook whose name is known. `tr` is the scratch placeholder
-- of an open that had to learn its name first, still on screen.
function M._open_named(opts, alias, abs, tr)
  -- the open ends here, with nothing opened: the scratch placeholder goes
  local function bail(ret)
    if tr then discard_placeholder(tr) end
    return ret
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
  local existing_buf = buffer_named(abs)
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
        return bail(nil)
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
      if tr then discard_placeholder(tr) end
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

  -- Force reload: the notebook in this buffer goes once the new open has
  -- answered (M._finish_open), and stays when it does not (the read that
  -- began this open puts it back, and so does a remote open that fails or
  -- is stopped). Nothing answers for a notebook the recovery gave up on,
  -- and a read would start nothing: it is refused with the line its calls
  -- fail with, which names the way back.
  local replaced = existing_buf > 0 and force and Notebook.get(existing_buf) or nil
  -- What a read that fails says comes after the buffer is put back, and after
  -- a redraw: the put back leaves insert mode, and the next screen update
  -- clears the message row. Not while an earlier message waits for Enter: a
  -- redraw then wipes it before it was read. `show` shows it, then: a line of
  -- the editor's own is fitted to the message area of that moment.
  local function say(show)
    if not (replaced and replaced.reloading) then return show() end
    vim.schedule(function()
      if vim.fn.state("s") == "" then pcall(vim.cmd.redraw) end
      show()
    end)
  end
  if replaced and replaced.alias == alias and replaced.detached and replaced.detached.blocked then
    local why = replaced.detached.message or M._notice_text.blocked_call
    say(function() M._call_failed(alias, "open", why, nil, { line = "jupynvim open failed: " .. tostring(why) }) end)
    return bail(existing_buf)
  end

  -- Idempotency #2: re-entrancy guard. The first M.open is mid-flight (a
  -- remote one waits for its answer, a local one for the pipe). A second
  -- BufReadCmd, explorer click or open of the name that comes in that time
  -- must NOT touch the notebook the first call is building (including the
  -- force-tear-down path below, which would wipe the new nb before the
  -- first open finishes). A remote open's placeholder is shown, as a click
  -- on a notebook already open focuses it.
  -- One from another backend is refused, and says so.
  if M._opening[abs] then
    opening_elsewhere(abs, alias)
    if tr then discard_placeholder(tr) end
    if existing_buf > 0 and vim.b[existing_buf].jupynvim_opening then
      local wins = vim.fn.win_findbuf(existing_buf)
      if #wins > 0 then
        pcall(vim.api.nvim_set_current_win, wins[1])
      else
        pcall(vim.api.nvim_set_current_buf, existing_buf)
      end
    end
    return existing_buf > 0 and existing_buf or nil
  end
  start_opening(abs, alias)

  -- Resolved only now, so a refocus or a refused open spawns nothing. A
  -- missing backend is a setup problem with a fix to point at, not a stack
  -- trace out of a scheduled callback: one line that names it, the whole of
  -- it in :messages and the log (connect.lua _core_failed). A remote backend
  -- is reached by the request below, with no wait.
  local cl
  if not alias then
    local ok, c = pcall(M._ensure_client)
    if not ok then
      done_opening(abs)
      say(function() M._core_failed(c) end)
      return
    end
    cl = c
  end
  -- The open goes ahead: start loading the library that builds the output rows and
  -- the images, away from this thread (the outputs of the notebook are built within
  -- the next moments). After the backend check, so an open that stops there loads nothing.
  OT.warm()

  -- The open starts the notebook's kernel: the backend answers with the
  -- notebook at once and boots the kernel in a task of its own, telling
  -- kernel_starting, kernel_start_done and kernel_ready as it goes. The Lua
  -- side then neither probes for a project env (auto_venv is the backend's
  -- walk) nor sends a start of its own. Not carried for a path still
  -- relative to a remote home: an old backend's rename of it may close the
  -- session, and the start goes by the RPC after the paint then.
  local start = not (alias and M._is_home_relative(abs)) and { auto_venv = M.config.auto_venv ~= false } or nil

  if alias then
    -- The notebook's own buffer says what is being opened, in the window
    -- that began the open, and the backend's answer fills it. Nothing waits:
    -- the editor keeps running, and <C-c> in the placeholder stops it. A
    -- notebook read again stays registered until the answer: an open that
    -- ends with no notebook puts it back (end_without_notebook).
    local ctx = { abs = abs, alias = alias, opts = opts, state = "waiting", replaced = replaced }
    local wins
    if tr then
      wins = vim.fn.win_findbuf(tr.buf)
      ctx.prev, ctx.alt = tr.prev, tr.alt
    end
    local buf = show_placeholder(ctx, wins)
    -- a scratch placeholder the named one replaced is wiped once nothing shows it
    if tr and vim.api.nvim_buf_is_valid(tr.buf) then pcall(vim.api.nvim_buf_delete, tr.buf, { force = true }) end
    request_open(ctx, start)
    return vim.api.nvim_buf_is_valid(buf) and buf or nil
  end

  -- A reply that comes after the wait ended has nobody: its session is closed
  -- and what the backend told of it is dropped.
  local function on_late(lerr, late)
    local lsid = type(late) == "table" and late.session_id
    if lerr or type(lsid) ~= "string" then return end
    M._close_session(cl, lsid)
  end
  M._asking[abs] = true
  -- Nothing queued may run while this waits (a timer, a callback of an
  -- earlier call, a second open): the answer is read from the backend's
  -- pipe, not through the event loop.
  -- (stand_ins: each image of an output comes as its box and a reference, and
  -- its bytes when it nears a window: notebook/image_fetch.lua; a backend
  -- that predates them ignores the flag and sends the bytes)
  local err, result, answered = cl:call_blocking("open", { path = abs, start_kernel = start, stand_ins = true }, 5000, on_late)
  M._asking[abs] = nil
  if err then
    done_opening(abs)
    -- The backend answered that it cannot read the file (a bad merge, say).
    -- What the file holds is in no notebook now, so the one that stays must
    -- not write over it unasked (BufWriteCmd). A backend that went away or
    -- did not answer says nothing about the file: call_blocking tells which
    -- (`answered`), and a call that went by call_sync is judged as before.
    local said = answered == true or (answered == nil and cl.job and err ~= "timeout")
    if replaced and said then replaced.unread_file = true end
    say(function() M._call_failed(alias, "open", err, cl, { line = "jupynvim open failed: " .. tostring(err) }) end)
    return
  end
  return M._finish_open({ abs = abs, alias = alias, opts = opts, cl = cl, replaced = replaced }, result)
end

-- The part of an open after the backend answered: the buffer, the notebook,
-- the first paint, the kernel the open started, and what waits for the paint.
-- `ctx` is { abs, alias, opts, cl, buf?, replaced? }: the notebook's name, its
-- backend (alias nil for this machine), the open's options and client, the
-- buffer a placeholder already holds, when one does, and the notebook a read
-- of the buffer replaces, which goes now that the new open has answered.
function M._finish_open(ctx, result)
  local abs, alias, opts, cl = ctx.abs, ctx.alias, ctx.opts, ctx.cl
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
      M._close_session(cl, sid)
      -- no notebook of this open stays: the placeholder it made goes
      if ctx.buf then discard_placeholder(ctx) end
      opening_elsewhere(abs, alias)
      return eb > 0 and eb or nil
    end
    if eb > 0 and Notebook.get(eb) then
      M._close_session(cl, sid)
      if ctx.buf then discard_placeholder(ctx) end
      return M.open(abs, opts)
    end
    start_opening(abs, alias)
  end

  -- The new open answered: the notebook it replaces goes, its session closed
  -- on the backend that holds it. Nothing of it draws from here on: an output
  -- sync or a refresh still on its way would land in the new notebook's buffer.
  local replaced = ctx.replaced
  if replaced and Notebook.get(replaced.buf) == replaced then
    replaced.reloading = true
    local old = M._live_client(replaced)
    if old then M._close_session(old, replaced.session_id) end
    Notebook.remove(replaced.buf)
    -- the old session's kernel went with it, and no note says so
    api_tell("_on_notebook_replaced", replaced.buf)
    -- this notebook's images only: another notebook's stay in the terminal
    pcall(Image.release_buffer, replaced.buf)
    -- A notebook-aware server (ty) still holds the old document, and on
    -- reopen the same client re-attaches, which is taken as already open,
    -- so it never saw the notebook as read again. Close it so the change
    -- that follows opens it afresh.
    pcall(function() require("jupynvim.lsp").close(replaced.buf) end)
  end

  -- Create or reuse the buffer of exactly this file (bufadd never takes a
  -- name this path is only part of or matches as a pattern, which
  -- bufnr(abs, true) did)
  local buf = ctx.buf or vim.fn.bufadd(abs)
  local was_named = ctx.buf and vim.api.nvim_buf_get_name(buf) or nil
  -- A placeholder already carries its name. Setting it again, on a buffer a
  -- window shows, makes the buffer its own alternate file.
  if not (ctx.buf and buffer_named(abs) == buf) then
    -- a placeholder named relative to the remote's home, shown: the rename
    -- makes its old name, which goes below, the window's alternate file
    local alts = {}
    if ctx.buf then
      for _, w in ipairs(vim.fn.win_findbuf(buf)) do alts[w] = window_alt(w) end
    end
    vim.api.nvim_buf_set_name(buf, abs)
    for w, alt in pairs(alts) do set_window_alt(w, alt) end
  end
  -- A placeholder named relative to the remote's home was renamed to the
  -- name the backend opened: the old name is left behind as a buffer of its
  -- own, which a later :edit of it would read as a file of this machine.
  if was_named and was_named ~= vim.api.nvim_buf_get_name(buf) then
    local stale = vim.fn.bufexists(was_named) == 1 and vim.fn.bufadd(was_named) or -1
    if stale > 0 and stale ~= buf and not Notebook.get(stale) then
      pcall(vim.api.nvim_buf_delete, stale, { force = true })
    end
  end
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
  -- the backend process that answered this open holds the notebook's session
  -- (recovery finds the notebooks a dead backend left through it)
  nb.client = cl
  -- label: the language the file names, shown in the footers until a kernel starts
  nb.notebook_meta = { language = ft, label = Notebook.label_from_metadata(snap.metadata) }
  -- The kernel the open started: the notebook knows its start is in flight
  -- before anything can ask for a run.
  if result.kernel_start == "started" then
    M.start_kernel(buf, nil, { carried = true })
  end
  -- the undo file read back below holds outputs as the last save showed them
  local uf = vim.api.nvim_buf_call(buf, function() return vim.fn.undofile(abs) end)
  M._restore_views(nb, uf)
  -- BufReadCmd pre-populates the buffer with one empty placeholder line per
  -- on-disk json line so plugins like snacks picker can call
  -- nvim_win_set_cursor without "Cursor position outside buffer" errors.
  -- _populate_buffer then replaces those placeholders with the rendered
  -- cells, and neither write may leave an undo step: a fresh `u` after open
  -- would jump back to a buffer of N empty lines under one giant "Markdown"
  -- cell. With 'undolevels' at -1 a change is not recorded and the history
  -- before it is dropped (the way :help clear-undo does it, without an
  -- insert that fires InsertEnter).
  do
    local prev = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
    local ok, err = pcall(M._populate_buffer, nb)
    vim.bo[buf].undolevels = prev
    if not ok then error(err, 0) end
  end
  -- Snapshot the rendered buffer text as the "saved" baseline. TextChanged
  -- compares against this to decide whether to force modified=true. Without
  -- a baseline, an open with no edits would still flip modified on the
  -- first internal repaint that fires TextChanged.
  nb.saved_hash = vim.fn.sha256(
    table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  -- the populate must not leave `modified` set, so :q does not prompt to save
  -- a freshly-opened file the user hasn't actually edited
  vim.bo[buf].modified = false
  read_undo(buf, uf)
  -- the cell guard's undo numbers from the populate above named states the
  -- wipe and the rundo replaced
  M._start_history(nb, uf)
  M._attach_autocmds(buf)
  -- The first render now, before the screen is first drawn with the notebook
  -- in it (the command mode cellmode.attach enters redraws at once, and the
  -- render it asks for comes on a later turn of the loop): drawn later, the
  -- first paint was the buffer's bare lines, with no cell frames and no rows
  -- for the images, and the notebook moved under the user a moment after it
  -- showed (D32: the first paint is the notebook as it stays). The render
  -- cellmode asks for draws it again once the window is set up below. It
  -- draws in the mode the notebook opens in (command): in the mode cellmode
  -- gives a buffer it does not know yet (edit), a markdown or raw cell 1 was
  -- its edit box in the first frame, and the notebook moved up a moment later.
  do
    require("jupynvim.notebook.cellmode").opening(buf)
    local w = vim.fn.bufwinid(buf)
    pcall(Render.refresh_sync, nb, w ~= -1 and w or vim.api.nvim_get_current_win(), { defer_images = true })
  end
  Keymaps.attach(buf, M)
  require("jupynvim.notebook.cellmode").attach(buf, M)

  -- Display the buffer FIRST so we have a real window for the synchronous
  -- option-setting that follows. Without this, win_findbuf is empty and
  -- conceallevel doesn't get applied before the first redraw - which made
  -- the literal "# %%[jupynvim:cell-sep]" markers flash visible on open.
  -- An open that showed a placeholder fills it where it is shown: the
  -- window the user is in when that shows it, else the first that does.
  -- With none showing it (the user went elsewhere) the notebook is shown
  -- here, in the current window.
  local cur_win
  local placeholder_wins = ctx.buf and vim.fn.win_findbuf(buf) or {}
  if #placeholder_wins > 0 then
    cur_win = vim.api.nvim_get_current_win()
    if not vim.tbl_contains(placeholder_wins, cur_win) then cur_win = placeholder_wins[1] end
  else
    vim.api.nvim_set_current_buf(buf)
    cur_win = vim.api.nvim_get_current_win()
  end
  -- A read typed in the window the cursor is in (an :edit in a zen float) has
  -- the buffer current there already: no BufEnter follows the attach above, so
  -- this window is the notebook's own from here (see _place_win).
  if cur_win == M._entered_win then nb._user_win = cur_win end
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
  -- the frames exist before anything can paint, FileType handlers included
  Render.render_now(nb, cur_win)

  -- The language servers wait for the first frame: M._after_paint attaches
  -- them with the interpreter the kernel's start names (kernel_starting),
  -- which pyright needs in its settings to resolve imports the way the kernel
  -- does.
  nb.kernel_python_path = nil
  nb.kernel_extra_paths = {}
  M._attach_language(nb, { open = true })

  done_opening(abs)
  -- What the backend said of the kernel's start before the notebook existed (an
  -- open that waited in the event loop) is told now, in the order it came,
  -- to a notebook that is built and shown.
  M._drain_early_kernel(sid)
  -- The first frame goes out now, before anything that has no part in it:
  -- the language servers, the interpreter's site-packages and the kernel's
  -- start run after it (M._after_paint, a start the open did not carry).
  -- A notice or a timer that ran inside the open would delay it.
  pcall(vim.cmd, "redraw")
  vim.schedule(function() M._after_paint(buf, nb) end)
  -- a backend that does not carry the start (an older one, or a path still
  -- relative to a remote home) is asked by the RPC, as before
  if result.kernel_start ~= "started" then
    -- the start is in flight from here: a run asked for before it is sent
    -- waits for it, and a plain start (the start key, the API) joins it, as it
    -- joins a start whose request went out (M.start_kernel): it takes the
    -- start's join number now
    local seq = M._begin_start(nb)
    nb.kernel_starting = true
    nb._start_ask = M._kernel_ask(nb)
    vim.schedule(function() M._start_marked(buf, nil, seq) end)
  end

  return buf
end

-- The FileType handlers a plugin made after the notebook's filetype was set,
-- run for its buffer. `nvim notebook.ipynb` opens the notebook while Neovim
-- starts, before a plugin manager has loaded the plugins it holds back for
-- later (LazyVim loads nvim-treesitter on its VeryLazy event, after the first
-- screen). A plain file does not have the problem: its BufReadPost loads them,
-- and lazy.nvim then runs the handlers they made. A notebook has no
-- BufReadPost, so the handler that starts treesitter's highlighting never ran
-- for it: Vim's regex syntax stayed on, which knows no cells, and painted the
-- Markdown as Python (an apostrophe began a string that ran on into the cells
-- below). Opened with :edit in a running Neovim it was right.
-- `seen` holds the ids of the handlers that have had their turn. Only a
-- handler in a group can be run alone, by its group; one added to a group that
-- was there before runs that group's older handlers once more, as a :edit does.
-- They run with the notebook current, as they do when a filetype is set: many
-- act on the current buffer and window (vim.treesitter.start() with no
-- argument, setlocal), and by now another may be current, a file tree that
-- opened with the start. Returns whether any ran.
function M._late_filetype(buf, seen)
  local groups, any = {}, false
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "FileType" })) do
    if au.id and not seen[au.id] then
      seen[au.id] = true
      if au.group and not au.buflocal and not groups[au.group] then
        groups[au.group] = true
        any = true
        pcall(vim.api.nvim_buf_call, buf, function()
          vim.api.nvim_exec_autocmds("FileType", { group = au.group, buffer = buf, modeline = false })
        end)
      end
    end
  end
  return any
end

-- Is Neovim still starting, plugins held back for later included? Yes before
-- VimEnter, before lazy.nvim's VeryLazy (it sets did_very_lazy when it fires
-- it), and for a second after VimEnter, for a manager that loads on a timer.
-- An open that waits for the backend in the event loop ends after VimEnter and
-- before VeryLazy, so VimEnter alone does not tell.
function M._starting_up()
  if vim.v.vim_did_enter == 0 then return true end
  if vim.g.lazy_did_setup and not vim.g.did_very_lazy then return true end
  return M._entered_at ~= nil and vim.uv.hrtime() - M._entered_at < 1e9
end

-- Watches for such handlers while Neovim starts: at VimEnter, at lazy.nvim's
-- VeryLazy, and a while after each. What a handler set that the notebook sets
-- its own way is set back.
function M._watch_late_filetype(nb)
  local buf = nb.buf
  local seen = {}
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "FileType" })) do
    if au.id then seen[au.id] = true end
  end
  local function check()
    if not vim.api.nvim_buf_is_loaded(buf) or Notebook.get(buf) ~= nb then return end
    if not M._late_filetype(buf, seen) then return end
    if vim.bo[buf].filetype == "python" then
      pcall(function() vim.bo[buf].indentexpr = "python#GetIndent(v:lnum)" end)
    end
    -- the parser it started has the whole buffer in it, and the regex syntax is on
    pcall(M._sync_treesitter_ranges, nb)
    -- the window options, the indent guides and what else a notebook sets each time it shows
    pcall(vim.api.nvim_exec_autocmds, "BufWinEnter", { group = "Jupynvim_" .. buf, buffer = buf, modeline = false })
  end
  local group = vim.api.nvim_create_augroup("JupynvimLateFiletype_" .. buf, { clear = true })
  local function later()
    vim.schedule(check)
    for _, ms in ipairs({ 100, 500 }) do vim.defer_fn(check, ms) end
  end
  if vim.v.vim_did_enter == 0 then
    vim.api.nvim_create_autocmd("VimEnter", { group = group, once = true, callback = later })
  else
    later()
  end
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "VeryLazy", once = true, callback = later })
end

-- What a read of the buffer takes and no model holds, given back once the text
-- is in: the filetype with its syntax, ftplugin and indent, the treesitter scope
-- and the language clients. :e! takes all of it, as it unloads the buffer. An
-- open ends here, and so does a read that stays on the notebook it had
-- (M._put_back), so the two cannot differ. The language servers of an open
-- (opts.open) wait for its first frame: M._after_paint attaches them with the
-- interpreter the kernel's start names. A notebook put back knows its
-- interpreter, and they attach at once. The buffer may be hidden by then
-- (:bufdo e!), and shows in no window.
function M._attach_language(nb, opts)
  opts = opts or {}
  local buf = nb.buf
  local ft = nb.notebook_meta.language
  -- Set filetype AFTER buffer display + window setup so FileType-driven
  -- plugins (treesitter, snippets, completion) see a fully-prepared buffer.
  -- Setting `filetype` fires FileType, which in turn loads ftplugin/indent
  -- via Neovim's runtime autocmds. For buffers created via nvim_buf_set_lines
  -- (instead of `:edit`) the indent file occasionally doesn't get sourced;
  -- explicitly source it so `for i in range(...):<CR>` auto-indents.
  vim.bo[buf].filetype = ft
  vim.api.nvim_buf_call(buf, function()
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
  if opts.open and M._starting_up() then M._watch_late_filetype(nb) end

  if not opts.open then
    -- Clients the read took that no configuration here starts again: a remote's
    -- relayed server, one a plugin attached. Before the attach below, which then
    -- finds them in place instead of starting more.
    for _, id in ipairs(nb._read_clients or {}) do
      local client = vim.lsp.get_client_by_id(id)
      if client and not client:is_stopped() then pcall(vim.lsp.buf_attach_client, buf, id) end
    end
    M._attach_lsp(buf, ft, nb.kernel_python_path, nb.kernel_extra_paths)
    -- Kernel-backed completion + hover via virtual LSP. Language-agnostic:
    -- the kernel's complete_request/inspect_request handle the actual work,
    -- so the same code path serves Python, Julia, R, anything with a kernel.
    -- Asked of the notebook's own backend, and only while it runs.
    pcall(function()
      require("jupynvim.lsp.kernel").attach(buf,
        function() return Notebook.get(buf) end,
        function() return M._live_client(Notebook.get(buf)) end)
    end)
    Render.refresh(nb, vim.fn.bufwinid(buf))
  end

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
end

-- What waits for the first frame: the kernel's completion and hover, and the
-- language servers. A python notebook's servers are given the interpreter the
-- kernel's spec names and its site-packages (basedpyright does not run the
-- interpreter to find them: it probes the filesystem under
-- <pythonPath>/../lib, and with Homebrew Python that path is empty), so they
-- wait for kernel_starting, which the backend sends right after it resolves
-- the kernel, and for the probe of the interpreter, a process that runs once
-- for an interpreter and is then remembered (backend/probes.lua). A remote
-- notebook's kernel is not on this machine, so it and any other language
-- attach at once.
function M._after_paint(buf, nb)
  if not vim.api.nvim_buf_is_valid(buf) or Notebook.get(buf) ~= nb then return end
  local ft = (nb.notebook_meta or {}).language or "python"
  -- the commands of the formatter plugins that read the whole buffer, on this notebook from its first frame
  -- (the servers below wait for the kernel's interpreter; lsp/savehooks.lua)
  pcall(function() require("jupynvim.lsp.savehooks").install(buf) end)
  -- Kernel-backed completion + hover via virtual LSP. Language-agnostic:
  -- the kernel's complete_request/inspect_request handle the actual work,
  -- so the same code path serves Python, Julia, R, anything with a kernel.
  -- Asked of the notebook's own backend, and only while it runs.
  pcall(function()
    require("jupynvim.lsp.kernel").attach(buf,
      function() return Notebook.get(buf) end,
      function() return M._live_client(Notebook.get(buf)) end)
  end)
  if nb.alias or ft ~= "python" then
    M._attach_lsp(buf, ft, nil, {})
    return
  end
  M._with_kernel_python(nb, function(py)
    if not vim.api.nvim_buf_is_valid(buf) or Notebook.get(buf) ~= nb then return end
    if not py then
      M._attach_lsp(buf, ft, nil, {})
      return
    end
    require("jupynvim.backend.probes").site_paths(py, function(extra)
      if not vim.api.nvim_buf_is_valid(buf) or Notebook.get(buf) ~= nb then return end
      nb.kernel_python_path, nb.kernel_extra_paths = py, extra
      nb._lsp_py, nb._lsp_extra = py, extra
      M._attach_lsp(buf, ft, py, extra)
    end)
  end)
end

-- `cb(py)` with the interpreter of the notebook's kernel as soon as it is
-- known: the first argument of its spec when that is a python this machine
-- can run, nil when it is not, when the start failed or when none is running.
-- While a start is in flight and has not named its spec yet, `cb` waits.
function M._with_kernel_python(nb, cb)
  local spec = nb.kernel_spec
  if spec then
    local py = type(spec.argv) == "table" and spec.argv[1] or nil
    local is_py = tostring(spec.language or ""):lower() == "python"
    cb(is_py and type(py) == "string" and vim.fn.executable(py) == 1 and py or nil)
    return
  end
  if not nb.kernel_starting then
    cb(nil)
    return
  end
  nb._spec_waiters = nb._spec_waiters or {}
  table.insert(nb._spec_waiters, cb)
end

-- the notebook's kernel spec is known (or the start failed: spec nil): every
-- waiter of _with_kernel_python goes on
local function flush_spec_waiters(nb)
  local waiters = nb._spec_waiters
  nb._spec_waiters = nil
  if not waiters then return end
  for _, w in ipairs(waiters) do
    local ok, err = pcall(M._with_kernel_python, nb, w)
    if not ok then Log.warn("kernel python waiter: " .. tostring(err)) end
  end
end
M._flush_spec_waiters = flush_spec_waiters

-- A start whose number and in-flight mark were taken when it was decided on
-- (the open's own, for a backend that does not carry it; the picker's): it is
-- made here, and when its request cannot even be made (a remote backend that
-- could not be reached) nothing is in flight any more, so the runs and the
-- language server that wait for it go on. The error is raised as before.
function M._start_marked(buf, kernel_name, seq)
  local nb = Notebook.get(buf)
  local ok, err = pcall(M.start_kernel, buf, kernel_name, { seq = seq })
  if ok then return end
  if nb and Notebook.get(buf) == nb and nb._start_seq == seq then
    nb.kernel_starting = nil
    flush_spec_waiters(nb)
    M._fail_pending_runs(nb)
    -- the plain starts that joined it get its error, once
    local waiters = nb._start_waiters
    nb._start_waiters = nil
    for _, w in ipairs(waiters or {}) do
      local wok, werr = pcall(w, tostring(err), nil)
      if not wok then Log.warn("start waiter: " .. tostring(werr)) end
    end
  end
  error(err, 0)
end

-- Attach LSP clients manually: lua/jupynvim/lsp/init.lua (M.attach) says why
-- and how.
function M._attach_lsp(buf, ft, py_path, extra_paths)
  return require("jupynvim.lsp").attach(buf, ft, py_path, extra_paths)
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
  -- Being read again, the buffer holds placeholder lines, not the notebook;
  -- closed, it holds nothing, and the model is the truth.
  if nb.reloading or not vim.api.nvim_buf_is_loaded(nb.buf) then return end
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
  -- the rows just written are what to_lines built: the colors paint from them
  for _, c in ipairs(nb.cells) do
    if c.cell_type == "code" then Notebook._shown_set(c) end
  end
  OT.await(8)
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

-- A read of the notebook (:e!, or :edit after :bdelete) unloaded the buffer
-- before the open ran: its text and autocommands went, and what M._attach_language
-- gives back, and after :bdelete its b: vars, keys and cell mode as well (Neovim
-- itself gives the window its options back). It did not end in a new notebook
-- (the backend is gone, the file no longer parses, the open was refused), so the
-- model and its session are as they were: the buffer gets them back, as the open
-- built them. The undo history is the open's too, read back from the undo file
-- when it fits, and the buffer reads as modified when it differs from what was
-- last saved.
function M._put_back(nb)
  local buf = nb.buf
  nb.reloading = nil
  -- wiped during the wait, when it had no autocommand to close the session
  if not vim.api.nvim_buf_is_valid(buf) then
    local cl = M._live_client(nb)
    if cl then cl:call("close", { session_id = nb.session_id }, function() end) end
    Notebook.remove(buf)
    return
  end
  -- :bdelete resets the b: vars with the keys and the options. :e! keeps them,
  -- and the place each cell remembers, which attaching again would forget.
  local closed = vim.b[buf].jupynvim_filetype == nil
  if closed then
    vim.b[buf].jupynvim_filetype = nb.notebook_meta.language
    vim.b[buf].jupynvim_alias = nb.alias
    vim.bo[buf].swapfile = false
  end
  M._populate_buffer(nb)
  wipe_undo(buf)
  local uf = vim.api.nvim_buf_call(buf, function() return vim.fn.undofile(nb.path) end)
  read_undo(buf, uf)
  M._start_history(nb, uf)
  M._attach_autocmds(buf)
  -- every time: it binds again after the FileType below, whose plugins map the
  -- same keys buffer-locally, as after an open
  Keymaps.attach(buf, M)
  if closed then
    require("jupynvim.notebook.cellmode").attach(buf, M)
    pcall(M._restore_cursor_positions, nb, buf, vim.fn.bufwinid(buf))
  end
  for win, view in pairs(nb._read_views or {}) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      vim.api.nvim_win_call(win, function() vim.fn.winrestview(view) end)
    end
  end
  nb._read_views = nil
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  vim.bo[buf].modified = vim.fn.sha256(text) ~= nb.saved_hash
  M._attach_language(nb)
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
  if not vim.treesitter or not vim.api.nvim_buf_is_loaded(nb.buf) then return end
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

  -- A Vimscript command, not a Lua callback: `call interrupt()` in a Vimscript
  -- autocommand stops the rest of the typed line or mapping (an error raised
  -- from a Lua callback does not), which is what a failed write of a plain
  -- file does (M._bufwrite).
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group, buffer = buf,
    command = ("if !v:lua.require'jupynvim'._bufwrite(%d, 'nb') | call interrupt() | endif"):format(buf),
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
        require("jupynvim.lsp").detach(args.buf, args.data.client_id)
        return
      end
      local nb = Notebook.get(buf)
      -- Bridge the client: a server without notebook support gets the code
      -- view, one that advertises notebookDocumentSync (ty etc.) the LSP
      -- notebook protocol, instead of choking on our rendered-cell view.
      if nb and client then
        pcall(function() require("jupynvim.lsp").on_attach(buf, client) end)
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
      -- status lines and the window for another redraw, so a typed key brought
      -- two redraw cycles instead of one (and the hash of the whole buffer on
      -- every key), and every frame of a stream output (its text change lands
      -- here) paid a second flush for it. A buffer that is modified stays so,
      -- whatever the hash says, so there is nothing to compare either.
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
    end,
  })
  -- An unload detaches every client just before BufUnload, in one turn: what
  -- detaches in that turn is what the buffer had.
  vim.api.nvim_create_autocmd("LspDetach", {
    group = group, buffer = buf,
    callback = function(args)
      local nb = Notebook.get(buf)
      if not nb then return end
      if not nb._detached then
        nb._detached = {}
        vim.schedule(function() nb._detached = nil end)
      end
      table.insert(nb._detached, args.data.client_id)
    end,
  })
  -- The window the cursor went into last with this notebook: a float counts
  -- for its place only when it is that one (_place_win). A picker's preview
  -- shows the buffer without the cursor going into it, with nvim_win_set_buf,
  -- which fires this BufEnter with the preview current but no WinEnter: a
  -- BufEnter counts only in the window the cursor entered (M._entered_win).
  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    group = group, buffer = buf,
    callback = function(ev)
      local nb = Notebook.get(buf)
      local win = vim.api.nvim_get_current_win()
      if nb and (ev.event == "WinEnter" or win == M._entered_win) then nb._user_win = win end
    end,
  })
  -- Leaving its last window: where the cursor was is the place the quit and a
  -- :wa save for a notebook no window shows.
  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      if nb then pcall(M._note_place_left, nb, buf) end
    end,
  })
  -- The last moment the windows' views are known: a read (:e!) empties the
  -- buffer, and the cursors with it. They and the clients come back when the
  -- read does not end in a new notebook (M._put_back).
  vim.api.nvim_create_autocmd("BufUnload", {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      if not nb then return end
      -- and the last moment its place can be read: :bdelete and a 'nohidden'
      -- switch unload it, and once unloaded it has no cells to read one from
      pcall(M._persist_cursor_positions, nb, buf)
      nb._read_views = {}
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
        if ok then nb._read_views[win] = view end
      end
      nb._read_clients = nb._detached
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group, buffer = buf,
    callback = function()
      local nb = Notebook.get(buf)
      -- A detached notebook has no session to close: it died with its backend,
      -- and a restore still in flight closes the one it made (Recover's reply).
      -- On its own backend, and only while that runs: a wipe never spawns a
      -- backend to close a session it never had.
      local cl = nb and nb.session_id and not nb.detached and M._live_client(nb)
      if cl then M._close_session(cl, nb.session_id) end
      pcall(function() require("jupynvim.lsp").close(buf) end)
      -- the markdown images of this notebook's cells, unless a second copy of
      -- the notebook (same cell ids) still shows them
      local md_keys = {}
      for _, c in ipairs(nb and nb.cells or {}) do
        for _, img in ipairs(require("jupynvim.notebook.embedded").list_images(c.id) or {}) do
          md_keys[#md_keys + 1] = c.id .. "_md_" .. img.idx
        end
      end
      Notebook.remove(buf)
      for _, onb in pairs(Notebook.all()) do
        for _, c in ipairs(onb.cells or {}) do
          for i = #md_keys, 1, -1 do
            if md_keys[i]:sub(1, #c.id + 4) == c.id .. "_md_" then table.remove(md_keys, i) end
          end
        end
      end
      -- this notebook's images only: another notebook's stay in the terminal
      pcall(Image.release_buffer, buf, md_keys)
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
-- _restore_cursor_positions). Called on save, on unload and on quit.
-- Cell identity for the sidecar: in-memory cell ids are regenerated on every
-- open (they aren't written to disk), so they can't key positions across a
-- reopen. We key by cell INDEX and validate with the cell's first source line
-- as a fingerprint, so a structurally-changed notebook won't restore a position
-- into the wrong cell (the fingerprint won't match -> we skip it).
local function _cell_fp(buf, r)
  return vim.api.nvim_buf_get_lines(buf, r.start, r.start + 1, false)[1] or ""
end

-- The window whose cursor is a notebook's place: the current one, else one in
-- this tab page, else one in another, of the windows that are not floating,
-- else the float the cursor went into last with it and has left. A float only
-- when it is the one the cursor went into with this notebook (nb._user_win:
-- the window of its BufEnter or WinEnter that the cursor entered, and, for a
-- notebook opened by an :edit typed in a float, the float M.open ran in): a
-- picker's preview places its own cursor, and is current only while
-- nvim_win_set_buf shows a buffer in it. Never the window Neovim lends an
-- autocommand: a :wa writes a notebook no window shows from there, with its
-- cursor on line 1.
local function _place_win(nb, buf)
  local cur, tab = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_tabpage()
  local here, there, user
  for _, w in ipairs(vim.fn.win_findbuf(buf)) do
    local kind = vim.fn.win_gettype(w)
    if w == cur and (kind == "" or w == nb._user_win) then return w end
    if kind == "" then
      if vim.api.nvim_win_get_tabpage(w) == tab then here = here or w else there = there or w end
    elseif w == nb._user_win then
      user = w
    end
  end
  return here or there or user
end

-- Where the cursor was when the notebook left its last window, in cell terms:
-- a reply that redraws it in the background rewrites its lines, which takes
-- Neovim's own mark of that place with them.
function M._note_place_left(nb, buf)
  local win = _place_win(nb, buf)
  if not win then return end
  local cl = vim.api.nvim_win_get_cursor(win)
  local idx, r = require("jupynvim.notebook.cellmode").cell_idx_at(buf, cl[1])
  if r then nb._left_at = { idx = idx, line = cl[1] - 1 - r.start, col = cl[2] } end
end

function M._persist_cursor_positions(nb, buf)
  -- A closed notebook has no cells to read a place from: what its unload
  -- wrote (BufUnload) stands.
  if not (nb and buf and vim.api.nvim_buf_is_loaded(buf)) then return end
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
  local CP = require("jupynvim.notebook.cursor_persist")
  local win = _place_win(nb, buf)
  if win then
    local cl = vim.api.nvim_win_get_cursor(win)
    local idx = CellMode.cell_idx_at(buf, cl[1])
    local r = ranges[idx]
    if r then
      entry.last = { idx = idx, line = cl[1] - 1 - r.start, col = cl[2], fp = _cell_fp(buf, r) }
    end
  else
    -- shown in no window: where it left its last one (on the last cell when
    -- a reply took the cells after it, as a window showing it would be), or,
    -- with no such place, what the last save wrote
    local left = nb._left_at
    local idx = left and math.min(left.idx, #ranges)
    local r = idx and ranges[idx]
    if r then
      entry.last = { idx = idx, line = left.line, col = left.col, fp = _cell_fp(buf, r) }
    else
      local ok, old = pcall(CP.load, key)
      entry.last = ok and type(old) == "table" and old.last or nil
    end
  end
  pcall(CP.save, key, entry)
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

-- What a save does once the backend has written the file: the buffer is not
-- modified any more, its saved text is the baseline for TextChanged, and the
-- undo history goes to disk.
function M._after_save(nb)
  nb.unread_file = nil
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

-- One save through the backend. Returns nil when the file is written, else
-- the message of the call that failed and whether that call timed out (the
-- backend is alive and answers nothing).
local function backend_save(nb)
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
  if rerr then return "replace_cells failed: " .. tostring(rerr), rerr == "timeout" end
  if rres and rres.ids then
    for i, new_id in ipairs(rres.ids) do
      if nb.cells[i] then nb.cells[i].id = new_id end
    end
  end
  local serr = cl:call_sync("save", { session_id = nb.session_id }, timeout)
  if serr then return "save failed: " .. tostring(serr) end
end

-- Returns true when the notebook's own file was written.
function M._save(nb)
  M._sync_model(nb)
  -- The editor is leaving: its VimLeavePre stopped the backend on purpose and no one recovers it. A write now
  -- (the save of an asynchronous formatter that Neovim waits for as it exits: conform's format_after_save) is made
  -- from the editor's copy, which writes the bytes a backend save does. (A notebook on a remote is saved as before.)
  if M._leaving and not nb.alias then return M._save_from_model(nb) == true end
  -- A notebook whose backend is being replaced waits for its restore (a remote
  -- one for longer, its backend takes longer to start), so the save goes to
  -- the session that holds the notebook's edits.
  local wait_ms = nb.alias and 30000 or 5000
  local err, stalled
  for _ = 1, 2 do
    if nb.detached and not nb.detached.blocked then M._recover_wait(nb, wait_ms) end
    if nb.detached then break end
    local gen = nb._recover_gen
    err, stalled = backend_save(nb)
    if not err then
      M._after_save(nb)
      return true
    end
    -- an error of the backend that is still the notebook's own is the answer;
    -- one that went away during the call is replaced, so save once more
    if not (nb.detached or nb._recover_gen ~= gen) then break end
  end
  -- Without a backend (the recovery gave up on it, or its restore does not
  -- answer in time, or it was lost again), or with a local one that is alive
  -- and answers nothing within the wait (a stopped process, a thrashing
  -- machine): the file is written from the editor's copy. :w never refuses.
  -- Only the replace_cells that timed out gives that: a timed out save may be
  -- the disk itself, which the Lua writer would meet inside the editor. Not a
  -- remote notebook: its stall ends in a dropped link within its wait, and the
  -- exit path takes over.
  if nb.detached or (stalled and not nb.alias) then return M._save_from_model(nb) == true end
  if err then M._notify_write(err, vim.log.levels.ERROR) end
  return false
end

-- ---------- the write of a notebook or of a jupynvim:// file ----------

-- A failed write stops the rest of the typed line or mapping, as a failed
-- write of a plain file does: the BufWriteCmd is a Vimscript command that
-- calls M._bufwrite and `call interrupt()` when it answers 0 (an error raised
-- from a Lua callback does not stop a line). What is told to the user is said
-- after the write (M._notify_write): inside the autocommand an error comes
-- with Neovim's header, "Error in BufWriteCmd Autocommands", and waits for
-- Enter.
--
-- Not stopped: a write no typed line or key drives (an autosave on another
-- event, a timer) and a write while Neovim starts (M._unattended_write); and
-- a write-all (:wa, :wqa, :xa) goes on to write the other buffers, and
-- stops after the last one it writes: a failing buffer leaves
-- g:jupynvim_interrupt_at at the last modified buffer after it, and that
-- buffer's write interrupts (its BufWritePost, or its BufWriteCmd for a
-- notebook or a jupynvim:// file). The record lives until the loop is idle or
-- the next line is typed (the autocommands of group jupynvim_write_chain,
-- backend/commands.lua).
--
-- The editor stays in the mode the write was asked in, as it does after a
-- failed write of a plain file. An interrupt keeps the mode only where
-- something takes it back before the next key is read (interrupt_keeps_mode):
-- the loop of Insert, Replace, Command-line and Terminal mode reads it as
-- CTRL-C and leaves the mode. There the write interrupts nothing and the keys
-- the mapping still holds are dropped instead (M._drop_rest: the vim.on_key
-- listener drops every key no one typed up to M._DROP_END, a typed key or the
-- loop being idle), as the error of a plain file's write drops them.
--
-- What a write a typed line or key drives says at WARN or above stays
-- readable until a key is pressed. Where Neovim draws a line of its own over
-- the last row (M._mode_line_covers: the mode line of Insert, Replace, Visual,
-- Select or Terminal mode, "recording @q"), the line is said after the write
-- with a newline at its end, so Neovim holds it under its own prompt, as it
-- holds a plain file's failed write; after the key the mode is the one
-- before. Nowhere else does a prompt come: not in Normal or Command-line mode,
-- not with 'showmode' off or 'cmdheight' other than 1, not for a notifier in
-- place of vim.notify, and not for a write no typed line or key drives.
local WRITE_ALL = {
  wa = true, wal = true, wall = true, wqa = true, wqal = true, wqall = true,
  xa = true, xal = true, xall = true,
}
-- the modifiers a typed write-all can start with: the shortest form Vim takes,
-- and the whole word
local WRITE_MODIFIERS = {
  { "sil", "silent" }, { "keepa", "keepalt" }, { "keepj", "keepjumps" },
  { "lockm", "lockmarks" }, { "conf", "confirm" }, { "uns", "unsilent" },
}
local function is_modifier(word)
  for _, m in ipairs(WRITE_MODIFIERS) do
    if #word >= #m[1] and m[2]:sub(1, #word) == word then return true end
  end
  return false
end

-- The first command of a typed line, after `:`, blanks and the modifiers
-- (with their `!`): "wa" for ":silent! wa | qa".
function M._first_command(line)
  line = tostring(line or ""):gsub("^[%s:]+", "")
  for _ = 1, 8 do
    local word, rest = line:match("^(%a+)!?%s+(.*)$")
    if not (word and is_modifier(word)) then break end
    line = rest:gsub("^[%s:]+", "")
  end
  return line:match("^(%a+)")
end

-- Whether the write that runs is one of a write-all: the typed line starts
-- with a write-all, or Neovim writes a buffer that is not the current one in
-- an autocommand window.
local function in_write_all()
  local line = M._cmdline_now
  if line ~= nil and WRITE_ALL[M._first_command(line) or ""] then return true end
  return vim.fn.win_gettype() == "autocmd"
end

-- The highest buffer, above `buf`, that a write-all still writes: modified,
-- loaded, named, and a buffer a write goes through (a plain file or one the
-- editor writes itself). 0 when there is none.
local function last_write_after(buf)
  local last = 0
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b > buf and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].modified
        and vim.api.nvim_buf_get_name(b) ~= ""
        and (vim.bo[b].buftype == "" or vim.bo[b].buftype == "acwrite") then
      last = b
    end
  end
  return last
end

-- True when no typed line or key drives the write that runs, so an interrupt
-- would reach code that is not the user's line:
--   - Neovim is still starting (a -c command: an interrupt there drops every
--     later -c, so a script that writes and quits never exits);
--   - a timer or job callback runs it (state() has "c": vim.fn.timer_start,
--     jobstart callbacks);
--   - an autocommand of another event runs it (an autosave on FocusLost,
--     BufLeave, InsertLeave, TextChanged: the interrupt would reach the code
--     that fired the event, also when a typed line fired it);
--   - no key was read since the loop was last idle (M._key_seen, set by
--     vim.on_key and cleared at SafeState: a vim.defer_fn or vim.schedule
--     callback, a remote client's command; neither carries "c" in state()).
-- A key-driven chain (a typed line, a mapping, a Lua callback mapping) has a
-- key read since the last idle loop, and its write interrupts.
function M._unattended_write()
  if vim.v.vim_did_enter == 0 then return true end
  if vim.fn.state():find("c", 1, true) then return true end
  -- "<stack>" has no value outside a sourced script, a function or an
  -- autocommand (E489), which a call from a test or a script can be
  local sok, stack = pcall(vim.fn.expand, "<stack>")
  for event in (sok and stack or ""):gmatch("(%w+) Autocommands for") do
    if event ~= "BufWriteCmd" then return true end
  end
  if not M._key_seen then return true end
  return false
end

-- Whether an interrupt stops the line that runs the write and leaves the
-- editor in its mode. Neovim's Normal mode loop (Normal, Visual, Select and
-- Operator-pending mode) takes the interrupt back before it reads the next
-- key. The loop of Insert, Replace, Command-line and Terminal mode reads it as
-- CTRL-C and leaves the mode, and so does a Normal mode command run from one of
-- them (CTRL-O: "niI", "niR", "niV", "ntT"), since that mode comes back before
-- the next key. A Lua call into the editor (vim.cmd, vim.fn, nvim_exec2)
-- below the write takes it back in any mode, and returns it to its caller
-- as an error that stops the caller's code; nvim_feedkeys is the one call that
-- runs keys without taking it back. Asked only after a failed write.
local function interrupt_keeps_mode()
  local m = vim.fn.mode(1)
  local c = m:sub(1, 1)
  if c == "v" or c == "V" or c == "\22" or c == "s" or c == "S" or c == "\19"
      or (c == "n" and m:sub(1, 2) ~= "ni" and m ~= "ntT") then
    return true
  end
  -- level 1 is this function, 2 is M._bufwrite, 3 what called it: nothing
  -- when the write came from a key or a typed line
  for level = 3, 200 do
    local info = debug.getinfo(level, "Sf")
    if not info then return false end
    if info.what == "C" then return info.func ~= vim.api.nvim_feedkeys end
  end
  return false
end

-- The record a typed line and a write-all leave ends when the loop is idle
-- (SafeState) and when the next line is typed (CmdlineLeave), never on a
-- vim.schedule: a notebook whose save waits on the loop would run that first.
function M._chain_clear()
  M._cmdline_now = nil
  local at = vim.g.jupynvim_interrupt_at
  if at ~= nil and at ~= 0 then vim.g.jupynvim_interrupt_at = 0 end
end

-- The key that ends the drop of a failed write's mapping (M._bufwrite): a key
-- that does nothing in every mode.
M._DROP_END = vim.api.nvim_replace_termcodes("<Ignore>", true, false, true)

-- The loop is idle (SafeState): no key is being run, so a write that comes
-- now is a timer's or an event's (M._unattended_write), and no mapping is
-- left whose keys a failed write drops.
function M._chain_idle()
  M._chain_clear()
  M._key_seen = false
  M._drop_rest = nil
end

-- The write of the notebook in `buf`. Returns false when there is none, else
-- true and whether the file was written (a refused write, an unread file, is
-- not).
local function write_notebook(buf)
  local nb = Notebook.get(buf)
  if not nb then return false end
  if nb.unread_file and vim.v.cmdbang ~= 1 then
    M._notify_write(M._unread_file_text(), vim.log.levels.ERROR)
    return true, false
  end
  local saved = M._save(nb)
  pcall(M._persist_cursor_positions, nb, buf)
  return true, saved
end

-- The write of the jupynvim:// file in `buf`: true and whether it was written.
local function write_remote(buf)
  local alias = vim.b[buf].jupynvim_alias
  local path = vim.b[buf].jupynvim_remote_path
  if not alias or not path then
    M._notify_write("jupynvim: buffer missing remote metadata", vim.log.levels.ERROR)
    return true, false
  end
  local client = M.client_for(alias)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local content = table.concat(lines, "\n") .. "\n"
  local b64 = vim.base64.encode(content)
  local err, _ = client:call_sync("fs_write",
    { path = path, content_b64 = b64 }, 30000)
  if err then
    -- the write's own failure: said at ERROR after the write (M._call_failed)
    M._call_failed(alias, "fs_write", err, client, { write = true })
    return true, false
  end
  vim.bo[buf].modified = false
  vim.notify(string.format("written %d lines to %s:%s", #lines, alias, path),
             vim.log.levels.INFO)
  return true, true
end

-- The buffers whose save events (BufWritePre, BufWritePost) a write is firing.
-- A write a hook starts for the same buffer (conform's update after an
-- asynchronous format, a hook that calls :w) fires nothing again: the events
-- fire once per outer write.
M._save_events = {}

-- Whether the write of `buf` that runs is firing its save events (a notebook or a
-- jupynvim:// file written by M._bufwrite).
function M._firing_save_events(buf) return M._save_events[buf] == true end

-- the event fire_save_event is firing, which M._exec_save_event reads
local firing = {}

-- The name the save events of `buf` give a hook (<afile>, <amatch>, the
-- event's file and match), nil for the buffer's own name. A notebook on a
-- remote is named by its path there, which a hook would take for a path of
-- this machine (a hook that makes the folder of the file on save would make
-- the remote's folders here, or fail on them): its events name it by its
-- address, jupynvim://<alias><path>, as a file of a remote is named, and a
-- hook that leaves the files of other machines alone (a name with a scheme,
-- as scp:// of netrw) leaves it alone too.
local function save_event_name(buf)
  local nb = Notebook.get(buf)
  -- (the path the remote opened, an absolute one)
  if nb and nb.alias and nb.path then return "jupynvim://" .. nb.alias .. nb.path end
  return nil
end

-- The notebooks whose buffer is named by its address for the length of a save event (as_address below), each with
-- the name it has the rest of the time and the file URI that name makes. A language server holds the notebook
-- under that URI, so every LSP URI of the buffer stays on it (lsp/init.lua, wrap_uris), Neovim's LSP client finds
-- the buffer by that name and reads that name for it (lsp/init.lua, wrap_file_names: the change tracking never takes
-- the address for a rename, the diagnostics land on the notebook), and the plugin's own code reads the buffer's real
-- name through M._file_name, never nvim_buf_get_name.
M._renamed = {}

-- The name of `buf` (0: the current buffer) the plugin goes by: its own name, and not the address a save event
-- gives it for its hooks.
function M._file_name(buf)
  if buf == nil or buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local r = M._renamed[buf]
  if r then return r.name end
  return vim.api.nvim_buf_get_name(buf)
end

local function is_folder(path)
  local st = vim.uv.fs_stat(path)
  return st ~= nil and st.type == "directory"
end

-- The folders a hook made for address `A` under `J`, the folder the name `jupynvim:` makes under the working
-- folder (a hook that makes the folder of a file on save makes the folder of an address too, as it is a relative
-- path to it) and that were not there before the event: the empty ones on A's head, deepest first, and `J` last.
-- A folder with something in it stays (rmdir refuses it) and so do the folders above it.
local function remove_made_folders(J, A)
  local parts = {}
  for part in (A:gsub("^%a[%w+.-]*://", "")):gmatch("[^/]+") do parts[#parts + 1] = part end
  -- (the last part is the file's own name: the head is the folder it is in)
  parts[#parts] = nil
  for i = #parts, 1, -1 do
    if not vim.uv.fs_rmdir(J .. "/" .. table.concat(parts, "/", 1, i)) then return end
  end
  vim.uv.fs_rmdir(J)
end

-- `run` (the autocmds of a save event) for notebook `buf` of a remote, which goes by its address `A`
-- (jupynvim://<alias><path>) while they run, as a jupynvim:// file and a file of netrw's scp:// do. The notebook's
-- buffer is named by its path on the remote, which a hook that reads `%` takes for a path of this machine (vim-mkdir
-- makes its folder here or fails on it, and an error of one hook ends the event for the hooks after it); a name with
-- a scheme keeps those hooks quiet, as the event's own name (save_event_name) does for the hooks that read
-- <afile>. The rename is made and undone with every event ignored and 'autochdir' off, and nothing of it stays: the
-- name, the alternate file of each window (a rename makes the old name one), the buffer a rename leaves behind, the
-- folder a hook made for the address. Every LSP URI of the buffer stays its file URI (M._renamed) and the plugin
-- reads its real name through M._file_name. A buffer that already has the address as its name is left alone (its
-- hooks read the notebook's own path, as before). Answers what `run` answers; an error of it is raised after
-- everything is put back.
local function as_address(buf, A, run)
  local R = M._renamed
  if R[buf] then return run() end
  if vim.fn.bufexists(A) == 1 then
    Log.info(("save events: %s is the name of another buffer; the events of buffer %d keep its own name"):format(A, buf))
    return run()
  end
  -- (Neovim's LSP client finds the notebook by its own name while it goes by the address: lsp/init.lua)
  pcall(function() require("jupynvim.lsp")._wrap_file_names() end)
  local N0, res, autochdir
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    N0 = vim.api.nvim_buf_get_name(buf)
    local alts = {}
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do alts[w] = window_alt(w) end
    local last = vim.fn.bufnr("$")
    -- (the name as the buffer shows it, `%` and bufname(): the one it was given, not the full name Neovim made of it,
    -- which follows the symlinks of the path as they are on this machine)
    local shown = vim.fn.bufname(buf)
    local cwd = vim.fn.getcwd()
    local J = cwd .. "/jupynvim:"
    local had = is_folder(J)
    local ei = vim.o.eventignore
    autochdir = vim.o.autochdir
    R[buf] = { name = N0, uri = vim.uri_from_bufnr(buf) }
    vim.o.eventignore = "all"
    vim.o.autochdir = false
    local renamed = pcall(vim.api.nvim_buf_set_name, buf, A)
    vim.o.eventignore = ei
    if not renamed then R[buf] = nil end
    res = vim.F.pack_len(pcall(run))
    -- every path from here: the name and the leftover buffers, with every event ignored
    ei = vim.o.eventignore
    vim.o.eventignore = "all"
    if renamed and vim.api.nvim_buf_is_valid(buf) then
      -- (given as it was shown when that is the same file: an absolute name, or a relative one in the folder it was
      -- relative to; the full name when a hook changed the folder)
      local back = shown
      if back == "" or not (back:find("^/") or back:find("^%a[%w+.-]*://") or vim.fn.getcwd() == cwd) then back = N0 end
      pcall(vim.api.nvim_buf_set_name, buf, back)
      if vim.api.nvim_buf_get_name(buf) ~= N0 then pcall(vim.api.nvim_buf_set_name, buf, N0) end
    end
    R[buf] = nil
    for b = last + 1, vim.fn.bufnr("$") do
      if b ~= buf and vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) == A
          and not vim.api.nvim_buf_is_loaded(b) and not vim.bo[b].buflisted then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
    vim.o.eventignore = ei
    for w, alt in pairs(alts) do set_window_alt(w, alt) end
    if not had and is_folder(J) then pcall(remove_made_folders, J, A) end
  end)
  -- ('autochdir' back after the notebook is no longer the current buffer of the call: turning it on changes the
  -- folder to that of the current buffer, which is the user's own)
  if autochdir and not vim.o.autochdir then vim.o.autochdir = true end
  if not ok then
    -- (the window could not be made: nothing of it stays, and the events run under the notebook's own name)
    Log.error(("save events: the address of buffer %d could not be given: %s"):format(buf, tostring(err)))
    R[buf] = nil
    if N0 and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == A then
      local ei = vim.o.eventignore
      vim.o.eventignore = "all"
      pcall(vim.api.nvim_buf_set_name, buf, N0)
      vim.o.eventignore = ei
    end
  end
  if not res then res = vim.F.pack_len(pcall(run)) end
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, res.n)
end

-- `run` for a jupynvim:// file: its name is its address already; a hook that makes the folder of the file makes
-- one here for it (a relative path), taken away after the event when it was not there before.
local function around_file(buf, run)
  local J = vim.fn.getcwd() .. "/jupynvim:"
  if is_folder(J) then return run() end
  local res = vim.F.pack_len(pcall(run))
  if is_folder(J) then pcall(remove_made_folders, J, vim.api.nvim_buf_get_name(buf)) end
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, res.n)
end

-- `run`, the autocmds of a save event of `buf`, as the kind of buffer it is needs them run: a notebook of a remote
-- under its address (as_address), a jupynvim:// file with the check of the folders, a notebook of this machine as
-- it is.
local function around_save_event(buf, run)
  local A = save_event_name(buf)
  if A then return as_address(buf, A, run) end
  if Notebook.get(buf) == nil and vim.b[buf].jupynvim_remote_path ~= nil then return around_file(buf, run) end
  return run()
end
M._around_save_event = around_save_event

-- Runs the autocmds of the event being fired, inside the command
-- fire_save_event gives Vim as a command: an error of a hook (a Lua callback or
-- a Vimscript command) is an error of that command, which the caller reads,
-- and never a message of Neovim's over the write. A name of its own
-- (save_event_name) is the event's pattern, fired with `buf` current: its own
-- autocmds (a language server's willSave and didSave) run as with `buffer`,
-- and every pattern is matched against that name.
function M._exec_save_event()
  local buf, name, event = firing.buf, firing.name, firing.event
  if not name then
    vim.api.nvim_exec_autocmds(event, { buffer = buf, modeline = false })
  else
    vim.api.nvim_buf_call(buf, function()
      vim.api.nvim_exec_autocmds(event, { pattern = name, modeline = false })
    end)
  end
  return 1
end

-- the text of an error of a hook for the line that says it: the first line,
-- without the chain of autocommand names Neovim puts before it
local function hook_error(err)
  local line = tostring(err):match("^[^\n]*")
  line = line:gsub('^.*Autocommands for "[^"]*": ', ""):gsub("^Vim%(%a+%):", ""):gsub("^Lua callback: ", "")
  return line
end

-- The work of an event: its hooks through the guard of a notebook, and what conform's own
-- format-on-save would run for it (lsp/format.lua).
local function save_event_work(buf, event, errs, warns)
  firing.event, firing.buf, firing.name = event, buf, save_event_name(buf)
  local function run()
    return around_save_event(buf, function()
      return pcall(vim.api.nvim_cmd, { cmd = "call", args = { "v:lua.require'jupynvim'._exec_save_event()" } }, {})
    end)
  end
  -- (a notebook's hooks run through the guard of lsp/savehooks.lua: they change its code rows only)
  local fired, ok, err, warn = pcall(function() return require("jupynvim.lsp.savehooks").fire(buf, event, run) end)
  if not fired then
    errs[#errs + 1] = ("jupynvim: %s: %s"):format(event, hook_error(ok))
  elseif not ok then
    errs[#errs + 1] = ("jupynvim: %s: %s"):format(event, hook_error(err))
  end
  if fired and warn and not vim.tbl_contains(warns, warn) then warns[#warns + 1] = warn end
  ok, err = pcall(function()
    require("jupynvim.lsp.format").on_save(buf, event == "BufWritePre" and "pre" or "post")
  end)
  if not ok then errs[#errs + 1] = ("jupynvim: %s: %s"):format(event, hook_error(err)) end
end

-- Fires `event` for the write of `buf`, as the write of any other buffer does
-- (a BufWriteCmd has to fire them itself, :help Cmd-event). The errors of a hook are
-- put in `errs`: the save goes on and they are said after it.
--
-- From here until the work of the event has ended (the hooks, the guard of a notebook's
-- hooks and conform's format on save), nothing but that work changes the rows, the
-- 'modifiable' option and the 'modified' flag of a notebook: its frame clock is held
-- (notebook/frame.lua), so the outputs and the redraws that arrive while a hook waits on
-- the event loop are drawn by the first frame after the event, and the rows a hook, the
-- guard and a formatter compare are the rows they were given. The hold is given back on
-- every path, an error of the work included.
local function fire_save_event(buf, event, errs, warns)
  local held = Notebook.get(buf) ~= nil
  if held then Frame.hold(buf) end
  local ok, err = pcall(save_event_work, buf, event, errs, warns)
  if held then pcall(Frame.release, buf) end
  if not ok then errs[#errs + 1] = ("jupynvim: %s: %s"):format(event, hook_error(err)) end
end

-- Called from the BufWriteCmd of a notebook (kind "nb") and of a jupynvim://
-- file (kind "remote"): writes the buffer and answers 1 (go on) or 0 (the
-- command interrupts). Raises nothing: an error of the write becomes an
-- ERROR said after it, and the write failed. A write failed when the buffer
-- is still modified after it.
--
-- A write fires BufWritePre before the buffer is read and BufWritePost after a
-- save that succeeded (never after a failed or refused one), as the write of a
-- plain file does: the hooks of an editor setup (format on save, a language
-- server's willSave and didSave) run for a notebook as for a file. A notebook's
-- hooks change its code rows only, in either cell mode (lsp/savehooks.lua): a
-- change of any other row is put back, and one that took a code row with it is
-- said once at WARN after the write.
function M._bufwrite(buf, kind)
  buf = tonumber(buf) or buf
  -- A write a hook starts while a notebook of a remote goes by its address (as_address) is met by the write command
  -- of jupynvim:// files as well as by the notebook's own, which writes it: this one has nothing to do.
  if kind == "remote" and M._renamed[buf] then return 1 end
  -- the outermost write of a typed line or key, where the mode line covers the
  -- last row, keeps its WARN lines too and marks what it kept (show_said)
  local outer = M._write_depth == 0
  if outer then M._write_holds = M._mode_line_covers() and not M._unattended_write() end
  M._write_enter()
  local events = type(buf) == "number" and not M._save_events[buf]
    and vim.api.nvim_buf_is_valid(buf) and (kind == "remote" or Notebook.get(buf) ~= nil)
  local errs, warns = {}, {}
  local held = false
  if events then
    M._save_events[buf] = true
    pcall(function() require("jupynvim.lsp.format").install() end)
    -- a formatter plugin's commands on this notebook (lsp/savehooks.lua): the plugin may have loaded since the open
    pcall(function() require("jupynvim.lsp.savehooks").install(buf) end)
    -- A cell action in flight (a call of the API a `:w` follows) lands before the first event: its reply
    -- redraws the cells, which no hook, the guard or a formatter may meet in the middle of its work. The
    -- frame clock is held from there until the last event has ended, the backend's save between the events
    -- included (it waits on the loop too): the rows the hooks, the guard and the save read are the rows
    -- the save leaves.
    held = Notebook.get(buf) ~= nil
    if held then
      pcall(M._settle, buf)
      Frame.hold(buf)
    end
    fire_save_event(buf, "BufWritePre", errs, warns)
  end
  local ok, wrote, saved = pcall(kind == "remote" and write_remote or write_notebook, buf)
  if not ok then
    pcall(M._notify_write, "jupynvim: write failed: " .. tostring(wrote):match("^[^\n]*"), vim.log.levels.ERROR)
  end
  local valid = type(buf) == "number" and vim.api.nvim_buf_is_valid(buf)
  -- whether the write failed, judged before a hook of BufWritePost can change the buffer
  local failed = not ok or (valid and vim.bo[buf].modified == true)
  if events then
    if ok and wrote and saved ~= false and valid and not failed then fire_save_event(buf, "BufWritePost", errs, warns) end
    if held then pcall(Frame.release, buf) end
    M._save_events[buf] = nil
    for _, e in ipairs(errs) do pcall(M._notify_write, e, vim.log.levels.ERROR) end
    for _, w in ipairs(warns) do pcall(M._notify_write, w, vim.log.levels.WARN) end
  end
  if outer then
    if M._write_holds and #M._said_in_write > 0 then M._said_in_write.wait = true end
    M._write_holds = nil
  end
  M._write_leave()
  if ok and not wrote then return 1 end
  valid = type(buf) == "number" and vim.api.nvim_buf_is_valid(buf)
  if not failed then
    -- the write of the buffer a write-all stops at: it worked, and the line stops
    if valid and vim.g.jupynvim_interrupt_at == buf then
      vim.g.jupynvim_interrupt_at = 0
      return 0
    end
    return 1
  end
  if M._unattended_write() then return 1 end
  if not interrupt_keeps_mode() then
    -- Insert, Replace or Command-line mode: the mode stays and the keys the
    -- mapping still holds are dropped; a write-all writes every other buffer
    M._drop_rest = true
    -- the drop ends at a key put after every key there is now: what comes
    -- after it was not in the line (a typed key it would keep anyway, or the
    -- <Esc> :normal makes when its keys run out, which must not be dropped)
    vim.api.nvim_feedkeys(M._DROP_END, "nt", false)
    return 1
  end
  if in_write_all() then
    local last = valid and last_write_after(buf) or 0
    if last > 0 then
      vim.g.jupynvim_interrupt_at = last
      return 1
    end
  end
  return 0
end

-- ---------- public API (called by keymaps) ----------

-- An error that is a line of the editor's own (text starting `jupynvim:`, such
-- as a blocked notebook's hint or the recovery's "the kernel is restarting"):
-- it says why no backend answered, not what a backend refused.
local function own_line(err)
  return tostring(err):sub(1, 9) == "jupynvim:"
end
M._own_line = own_line

-- An execute the backend refused, shown. "kernel not started" alone is
-- unactionable: while a start is in flight (first use may be pip-installing
-- ipykernel into the env) it is said calmly, asking for the run that was
-- refused again (`retry`, "Run the cell again" when not given); otherwise
-- the actual start failure goes with it.
local function show_execute_error(nb, err, retry)
  if tostring(err):find("kernel not started") then
    if nb.kernel_starting then
      local again = retry or "Run the cell again"
      local whole = "jupynvim: kernel is still starting (first use of an env may install ipykernel; can take a minute). "
        .. again .. " once \"kernel started\" appears."
      -- the request to run again is the way back: kept in every form
      M._forms_of(whole, {
        whole,
        "jupynvim: kernel is still starting. " .. again .. " once \"kernel started\" appears.",
        "jupynvim: kernel is still starting; " .. again:lower(),
        "jupynvim: kernel starting; " .. again:lower(),
      })
      M._say_own(whole, vim.log.levels.WARN)
      return
    elseif nb.kernel_error then
      err = tostring(err) .. "\n  last start_kernel error: " .. (M._start_error_text(nb.kernel_error))
    end
  end
  M._call_failed(nb.alias, "execute", err, M._nb_client(nb), { line = "execute: " .. tostring(err) })
end

-- ---------- runs asked for while the kernel starts ----------
--
-- A run asked for while the notebook's kernel is starting (the open's own
-- start, a start by request, a restart, the kernel picker's start) waits: its
-- cells show as queued, nothing is sent (the backend has no kernel to run it
-- and would refuse it), and the runs go to the kernel, in the order they were
-- asked for, once the start succeeded (M._flush_pending_runs). A start that
-- fails (M._fail_pending_runs), a stop, a restart, a kernel that dies and a
-- backend that exits release them (M._release_pending), an interrupt takes
-- back the ones not sent yet (M._take_back_pending_runs), and a closed
-- notebook drops them; none of them says anything of its own, the start's
-- one line is the only message. A session whose kernel calls a recovery
-- holds (w1-restart) queues nothing here: its runs go to that hold.
-- `nb._pending_runs` is the list of the entries still to be sent, each
-- { cells = { cell, ... }, retry = "...", sending = bool }. The entry being
-- sent stays at its head until its last request was answered, so a run asked
-- for in the meantime waits behind it and a release reaches the entries that
-- did not start.

-- whether a run asked for now waits: earlier ones are still to be sent, or the
-- kernel is not up and a start is in flight
local function must_queue(nb, cl)
  if nb._pending_runs and #nb._pending_runs > 0 then return true end
  if not (nb.kernel_starting and not nb.kernel_started) then return false end
  -- A recovery holds the session's kernel calls in the RPC client until its
  -- kernel is up (rpc.lua's hold, w1-restart), and says what becomes of them:
  -- they go out on kernel_ready, fail with the stalled line, an interrupt takes
  -- them back. A run then goes there, as it did, not into this queue.
  if nb.detached or (cl and cl.held_kernel and cl:held_kernel(nb.session_id)) then return false end
  return true
end

-- `cells` wait for the start: marked queued, as one entry
local function queue_run(nb, cl, cells, retry)
  for _, c in ipairs(cells) do nb:mark_queued(c.id) end
  nb:ran_through(cl)
  local list = nb._pending_runs
  if not list then
    list = {}
    nb._pending_runs = list
  end
  list[#list + 1] = { cells = cells, retry = retry }
  Render.refresh(nb, vim.fn.bufwinid(nb.buf))
end

function M.run_cell(buf, opts)
  opts = opts or {}
  local nb = Notebook.get(buf)
  if not nb then return end
  -- an interrupt made while the kernel's calls are held (M.interrupt_kernel)
  -- takes back every run made before it: this run is one when the count has
  -- moved by the time its source is answered
  local ti = nb._interrupts or 0
  Notice.clear(nb, "restored")
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cell_id, range = nb:cell_at_line(lnum)
  if not cell_id then return end
  local cell = nb:get_cell(cell_id)
  -- Push current source to backend, then execute
  local cl = M._nb_client(nb)
  cl:call("update_cell_source", { session_id = nb.session_id, cell_id = cell.id, source = cell.source }, function(err)
    if err then
      M._call_failed(nb.alias, "update_cell_source", err, cl, { line = "update_cell_source: " .. tostring(err) })
      return
    end
    -- For markdown cells, just re-render
    if cell.cell_type == "markdown" then
      vim.schedule(function() Render.refresh(nb, vim.fn.bufwinid(buf)) end)
      if opts.advance then vim.schedule(function() M._advance_after_run(buf) end) end
      return
    end
    if (nb._interrupts or 0) ~= ti then
      Log.info("run_cell: taken back by an interrupt made while the kernel's calls were held; nothing was queued")
      return
    end
    -- the kernel is starting: the run waits for it (see queue_run)
    if must_queue(nb, cl) then
      queue_run(nb, cl, { cell })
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
        -- taken back by an interrupt: the run was cancelled, not refused
        if err2 ~= RPC.TAKEN_BACK then show_execute_error(nb, err2) end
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
-- While the kernel is starting the run waits as one entry (queue_run).
-- `on_done` runs once the last request was answered, or the run failed.
-- `premarked`: the cells were queued already (an entry of nb._pending_runs,
-- sent by M._flush_pending_runs): nothing waits, nothing is marked again.
local function run_chain(nb, cells, retry, on_done, premarked)
  if #cells == 0 then
    if on_done then on_done() end
    return
  end
  local buf = nb.buf
  -- resolve the client BEFORE marking anything: a remote backend that has
  -- to be respawned can raise here, and nothing would release the cells
  local cl = M._nb_client(nb)
  -- an interrupt made while the kernel's calls are held, or while the runs
  -- wait for a start (M.interrupt_kernel), takes the rest of the chain back,
  -- as it does a single run
  local ti = nb._interrupts or 0
  local function taken() return (nb._interrupts or 0) ~= ti end
  if not premarked then
    if must_queue(nb, cl) then return queue_run(nb, cl, cells, retry) end
    for _, c in ipairs(cells) do nb:mark_queued(c.id) end
    nb:ran_through(cl)
    Render.refresh(nb, vim.fn.bufwinid(buf))
  end
  local i = 0
  local function finish()
    if on_done then on_done() end
  end
  local function fail(show)
    for j = i, #cells do nb:unqueue(cells[j].id) end
    -- the notebook was closed while the run was still being submitted:
    -- "no session" is expected, not news
    if Notebook.get(buf) ~= nb then return finish() end
    Render.refresh(nb, vim.fn.bufwinid(buf))
    if show then show() end
    finish()
  end
  local function step()
    i = i + 1
    local c = cells[i]
    if not c then return finish() end
    if taken() then
      Log.info("run chain: taken back by an interrupt made while the kernel's calls were held")
      return fail()
    end
    cl:call("update_cell_source", { session_id = nb.session_id, cell_id = c.id, source = c.source }, function(err)
      if err then
        return fail(function()
          M._call_failed(nb.alias, "update_cell_source", err, cl, { line = "update_cell_source: " .. tostring(err) })
        end)
      end
      if taken() then
        Log.info("run chain: taken back by an interrupt made while the kernel's calls were held")
        return fail()
      end
      cl:call("execute", { session_id = nb.session_id, cell_id = c.id }, function(err2)
        if err2 == RPC.TAKEN_BACK then return fail() end
        if err2 then
          return fail(function() show_execute_error(nb, err2, retry) end)
        end
        step()
      end)
    end)
  end
  step()
end

-- The start of the notebook's kernel succeeded: the runs that waited for it
-- go to the kernel, in the order they were asked for, each entry sent once
-- the one before it was. The source they run is the one the cells hold now,
-- as a pending cell of VS Code runs the text it has when the kernel is up; a
-- cell that was deleted or turned into text meanwhile is not run.
function M._flush_pending_runs(nb)
  local list = nb._pending_runs
  if not list then return end
  M._sync_model(nb)
  local function step()
    -- released meanwhile (a stop, a restart, a death, the backend), or the
    -- notebook was closed: nothing of it runs any more
    if nb._pending_runs ~= list then return end
    if Notebook.get(nb.buf) ~= nb then
      nb._pending_runs = nil
      return
    end
    local entry = list[1]
    if not entry then
      nb._pending_runs = nil
      return
    end
    entry.sending = true
    local cells, dropped = {}, false
    for _, c in ipairs(entry.cells) do
      local cur = nb:get_cell(c.id)
      if cur and cur.cell_type == "code" then
        cells[#cells + 1] = cur
      else
        dropped = nb:unqueue(c.id) or dropped
      end
    end
    if dropped then Render.refresh(nb, vim.fn.bufwinid(nb.buf)) end
    local function done()
      if nb._pending_runs ~= list then return end
      table.remove(list, 1)
      step()
    end
    local ok, err = pcall(run_chain, nb, cells, entry.retry, done, true)
    if not ok then
      for _, c in ipairs(cells) do nb:unqueue(c.id) end
      Render.refresh(nb, vim.fn.bufwinid(nb.buf))
      vim.notify("execute: " .. tostring(err), vim.log.levels.ERROR)
      done()
    end
  end
  step()
end

-- The start failed (the newest one's outcome): the runs that waited for it are
-- released and the cells show what they showed before. The start's own line
-- is the message; nothing is added.
function M._fail_pending_runs(nb)
  local list = nb._pending_runs
  if not list then return end
  nb._pending_runs = nil
  local changed = false
  for _, entry in ipairs(list) do
    -- an entry being sent keeps its own books
    if not entry.sending then
      for _, c in ipairs(entry.cells) do changed = nb:unqueue(c.id) or changed end
    end
  end
  if changed then Render.refresh(nb, vim.fn.bufwinid(nb.buf)) end
end

-- An interrupt (M.interrupt_kernel): the runs that wait for the start and
-- were not sent yet are taken back, and their cells show what they showed
-- before; an entry being sent stays, the interrupt reaches its kernel. Returns
-- how many entries were taken back.
function M._take_back_pending_runs(nb)
  local list = nb._pending_runs
  if not list then return 0 end
  local keep, taken, changed = {}, 0, false
  for _, entry in ipairs(list) do
    if entry.sending then
      keep[#keep + 1] = entry
    else
      taken = taken + 1
      for _, c in ipairs(entry.cells) do changed = nb:unqueue(c.id) or changed end
    end
  end
  -- the same list stays (the flush in progress compares it), with only the
  -- entry being sent in it
  for i = #list, 1, -1 do list[i] = nil end
  for i, entry in ipairs(keep) do list[i] = entry end
  if #list == 0 then nb._pending_runs = nil end
  if changed then Render.refresh(nb, vim.fn.bufwinid(nb.buf)) end
  return taken
end

function M.run_all(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  Notice.clear(nb, "restored")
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
  Notice.clear(nb, "restored")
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
  Notice.clear(nb, "restored")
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

-- A cell action's reply redraws the cells. One that comes after the notebook
-- closed (it waited for a backend being replaced, or for a slow remote) leaves
-- its change in the model: a write would load the buffer, which reads the file
-- over the notebook. Returns whether it drew.
local function redraw_cells(nb)
  if not vim.api.nvim_buf_is_loaded(nb.buf) then return false end
  M._populate_buffer(nb)
  Render.refresh(nb, vim.fn.bufwinid(nb.buf))
  return true
end

-- `cb(index)` fires once the cell actually exists, after the backend answers
-- and the buffer has been repopulated. Callers that need to fill the new cell
-- must use it: the insert is async, so anything scheduled on the next tick
-- races the RPC and writes into the pre-insert buffer layout. A reply that
-- comes after the notebook closed puts the cell in the model and skips `cb`.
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
    if err then
      M._call_failed(nb.alias, "insert", err, cl, { line = "insert: " .. tostring(err) })
      return
    end
    -- Insert into local cells
    table.insert(nb.cells, insert_at + 2, { id = res.cell_id, cell_type = "code", source = "", outputs = {} })
    if not redraw_cells(nb) then return end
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
        M._call_failed(nb.alias, "update_cell_source", err, cl, {
          line = "update_cell_source backend sync failed: " .. tostring(err), level = vim.log.levels.WARN })
      end
    end)
  if cell_type and cell_type ~= "code" then
    cl:call("set_cell_type",
      { session_id = nb.session_id, cell_id = cell.id, cell_type = cell_type }, function(err)
        if err then
          M._call_failed(nb.alias, "set_cell_type", err, cl, {
            line = "set_cell_type backend sync failed: " .. tostring(err), level = vim.log.levels.WARN })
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
    if err then
      M._call_failed(nb.alias, "delete", err, cl, { line = "delete: " .. tostring(err) })
      return
    end
    -- Remove locally
    for i, c in ipairs(nb.cells) do
      if c.id == cur_id then table.remove(nb.cells, i); break end
    end
    if snapshot then record_undo(buf, snapshot, no_record) end
    if #nb.cells == 0 then
      cellop_begin(buf)
      cl:call("insert_cell", { session_id = nb.session_id, after_index = -1, cell_type = "code" }, function(err, res)
        cellop_end(buf)
        if err then M._call_failed(nb.alias, "insert", err, cl, { line = "insert: " .. tostring(err) }) end
        if res then table.insert(nb.cells, { id = res.cell_id, cell_type = "code", source = "", outputs = {} }) end
        redraw_cells(nb)
      end)
    else
      redraw_cells(nb)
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
    if err then
      M._call_failed(nb.alias, "move", err, cl, { line = "move: " .. tostring(err) })
      return
    end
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
    if not redraw_cells(nb) then return end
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
  -- The buffer text is unchanged, but what a language server is told is not
  -- (a markdown cell is blank in the code view): drop the cached view and
  -- send the servers the new one.
  nb._lsp_gen = (nb._lsp_gen or 0) + 1
  pcall(function() require("jupynvim.lsp").refresh(buf) end)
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
      M._call_failed(nb.alias, "set_cell_type", err, cl, {
        line = "set_cell_type backend sync failed: " .. tostring(err), level = vim.log.levels.WARN })
    end
  end)
end

-- Push a python interpreter path to the Python language servers attached to
-- this buffer. Without this, basedpyright uses its bundled interpreter (no
-- numpy / no project deps) and shows spurious "Import 'numpy' could not be
-- resolved" diagnostics on every notebook. Each server is told in the form it
-- reads (lua/jupynvim/lsp/env.lua).
function M._sync_lsp_python_path(buf, py_path, extra_paths)
  return require("jupynvim.lsp.env").python_change(buf, py_path, extra_paths)
end

-- The Python language servers of the notebook follow the interpreter of the
-- kernel that started, so import resolution matches what `pip list` in that
-- env reports. Local-only, since the servers run on the user's machine and
-- cannot introspect a remote python. Its site-packages directories come from
-- backend/probes.lua (asked without blocking, remembered). Nothing is sent to
-- a server that was given this interpreter and these directories when it
-- attached (M._after_paint) or by an earlier start.
local function sync_kernel_python(nb, py)
  nb.kernel_python_path = py
  -- Defensive: don't try to run a python path that isn't here
  if vim.fn.executable(py) ~= 1 then return end
  require("jupynvim.backend.probes").site_paths(py, function(extra)
    if Notebook.get(nb.buf) ~= nb then return end
    nb.kernel_extra_paths = extra
    if nb._lsp_py == py and vim.deep_equal(nb._lsp_extra or {}, extra) then return end
    nb._lsp_py, nb._lsp_extra = py, extra
    M._sync_lsp_python_path(nb.buf, py, extra)
  end)
end

-- Each start and stop of a notebook's kernel takes the next number of
-- nb._kernel_ask, the order they were made in: their answers come in any
-- order, since the backend runs each in a task of its own.
local function kernel_ask(nb)
  nb._kernel_ask = (nb._kernel_ask or 0) + 1
  return nb._kernel_ask
end
M._kernel_ask = kernel_ask

-- A caller's on_done runs where the answer is: one that raises is reported and
-- the code after it (the rest of a start) goes on.
local function call_done(fn, ...)
  -- what a callback raised is no error of a call (those go through
  -- M._call_failed): it is reported here, and the code after it goes on
  local ok, raised = pcall(fn, ...)
  if not ok then vim.notify("jupynvim: a callback failed: " .. tostring(raised), vim.log.levels.ERROR) end
end

-- A kernel runs in the notebook's session now. Whatever brought it says so
-- here: the answer of a start (`ask`, its number) or of a restart (a restart
-- of a kernel that died or was stopped brings one back too), or the backend's
-- note that a kernel started, which comes just before that answer (the kernel
-- API passes it on, so what it tells of the new kernel finds the notebook
-- up). `info` is the reply or the note. The answer of a start made before
-- another start still on its way leaves the notebook starting.
function M._kernel_up(nb, info, ask)
  if ask == nil or nb._start_ask == ask then nb.kernel_starting = nil end
  nb.kernel_error = nil
  nb.kernel_started = true
  -- the language of the kernel that started is the footers' label (a reply without
  -- one, from an older backend, keeps the earlier label)
  if type(info) == "table" and type(info.language) == "string" and info.language ~= "" then
    local was = Notebook.language_label(nb)
    nb.kernel_language = info.language
    -- a kernel of another language than the file's changes the code view
    -- (the IPython rules apply to Python only): tell the servers
    if Notebook.language_label(nb) ~= was then
      pcall(function() require("jupynvim.lsp").refresh(nb.buf) end)
    end
  end
  -- the language servers of the notebook learn the kernel's environment: its
  -- project or libraries (lsp/env.lua; a Python server's interpreter comes with
  -- the start's reply, M.start_kernel)
  pcall(function() require("jupynvim.lsp").on_kernel(nb.buf, nb, info) end)
end

-- ---------- start errors that name a kernel ----------
-- The backend fails a start that names a kernelspec whose interpreter cannot
-- be found with one line, `kernel '<name>' cannot start: <path> is missing`
-- (or `<name> was not found on PATH`); a default start that matched only such
-- kernelspecs with `no working kernel for '<name>': ...`; and a notebook whose
-- kernelspec and language match nothing with `no kernelspec found for ...`.
-- Each is said with the way out, the kernel picker.

-- The text of a start error for the user (without the editor's own prefix),
-- and whether it is one of those above.
function M._start_error_text(err)
  err = tostring(err)
  if err:find("^kernel '[^']+' cannot start: ") then
    return err .. ". Pick another kernel with :JupynvimKernel.", true
  end
  if err:find("^no working kernel for ") or err:find("^no kernelspec found for ") then
    return err .. ". Pick a kernel with :JupynvimKernel.", true
  end
  return err, false
end

-- The one line a failed start shows. `prefix` words an error that is none of
-- the above, as the site always did ("start_kernel" unless given).
function M._start_error_line(err, prefix)
  local text, named = M._start_error_text(err)
  if named then return "jupynvim: " .. text end
  return (prefix or "start_kernel") .. ": " .. text
end

-- Why a kernelspec of the kernel list cannot start, as the backend words it
-- in a start error.
local function broken_why(b)
  if b.reason == "not on PATH" then return tostring(b.path) .. " was not found on PATH" end
  return tostring(b.path) .. " is " .. tostring(b.reason)
end

-- A default start (or a restart, which resolves the notebook's kernel again)
-- found no kernel to take: the kernel picker opens for the notebook, once, and
-- only with a UI attached. An explicit choice, or a failure that names one
-- kernel, never opens it.
function M._offer_kernel_picker(nb, err)
  err = tostring(err)
  if not (err:find("^no working kernel for ") or err:find("^no kernelspec found for ")) then return end
  if nb._picker_offered or #vim.api.nvim_list_uis() == 0 then return end
  nb._picker_offered = true
  local buf = nb.buf
  vim.schedule(function()
    if Notebook.get(buf) == nb and vim.api.nvim_buf_is_valid(buf) then M.kernel_picker(buf) end
  end)
end

-- A start that failed: its one line, the error kept for a run the kernel
-- refuses later, and the picker offered when a default start found no kernel.
-- `opts.prefix` words an error that names no kernel, `opts.default` is a start
-- that named none (so there was no choice of the user's to fail).
-- `opts.client` is the backend that answered: the line is said as any failed
-- call's is (M._call_failed: a remote's notice, a line said once).
function M._start_failed(nb, err, opts)
  opts = opts or {}
  nb.kernel_error = tostring(err)
  M._call_failed(nb.alias, opts.prefix or "start_kernel", err, opts.client,
    { line = M._start_error_line(err, opts.prefix) })
  if opts.default then M._offer_kernel_picker(nb, err) end
end

-- The notice of a kernel that started or restarted in place of the
-- notebook's own, which cannot: what replaced it, and why.
local function replaced_note(res)
  local rep = type(res) == "table" and res.replaced
  if type(rep) ~= "table" or not rep.kernel_name then return "" end
  return " (the notebook's kernel '" .. tostring(rep.kernel_name) .. "' cannot start: "
    .. tostring(rep.path) .. " is " .. tostring(rep.reason) .. ")"
end

-- The kernel starts of a notebook are numbered in the order this editor asks
-- for them (a start, the picker's start, a restart). A start that ends
-- because its notebook was closed or reloaded, or because a newer start
-- replaced it, is not a failure for the user to read: only the newest
-- start's outcome clears kernel_starting, and only its error is shown and
-- kept in kernel_error. An older start that did start its kernel is still
-- told, as every start was before the backend stopped replaced ones, unless
-- a newer start's outcome was told first.
function M._begin_start(nb)
  nb._start_seq = (nb._start_seq or 0) + 1
  return nb._start_seq
end

-- What the outcome of start `seq` of `nb` is to the editor: "newest", "older"
-- (a newer start began, and no outcome of a newer one was told yet) or
-- "gone" (the notebook was closed or reloaded, or a newer outcome was told).
-- A "newest" or "older" outcome that is told is marked with M._start_told.
function M._start_outcome(nb, seq)
  if Notebook.get(nb.buf) ~= nb then return "gone" end
  if seq == nb._start_seq then return "newest" end
  if seq > (nb._start_told or 0) then return "older" end
  return "gone"
end

function M._start_told(nb, seq)
  nb._start_told = seq
end

-- What the editor sets up in a python kernel it starts, silently, so figures
-- show inline. It must not import matplotlib: that import alone takes some
-- 300 ms of the kernel's first moments, and most notebooks never plot. When
-- matplotlib is loaded already the magic runs; otherwise the backend is chosen
-- through MPLBACKEND, which matplotlib reads when a cell first imports it.
M._INLINE_PLOTS = "try:\n"
  .. "    import sys as _jnv_s\n"
  .. "    if 'matplotlib' in _jnv_s.modules:\n"
  .. "        get_ipython().run_line_magic('matplotlib', 'inline')\n"
  .. "    else:\n"
  .. "        import os as _jnv_o, importlib.util as _jnv_u\n"
  .. "        _jnv_o.environ['MPLBACKEND'] = 'module://matplotlib_inline.backend_inline' if _jnv_u.find_spec('matplotlib_inline') else 'module://ipykernel.pylab.backend_inline'\n"
  .. "        del _jnv_o, _jnv_u\n"
  .. "    del _jnv_s\n"
  .. "except Exception:\n"
  .. "    pass\n"

-- ---------- what the backend says of a kernel start ----------
--
-- An open starts the notebook's kernel (its `start_kernel` param), and the
-- backend tells how it goes: kernel_starting once the spec is resolved (its
-- interpreter, before it is spawned), kernel_start_done when the start ends
-- (the result of start_kernel, or its error) and kernel_ready when the kernel
-- answers kernel_info (idle). A start by RPC (the picker, a restart) gets the
-- same kernel_ready after its reply. A notice for a session this editor does
-- not know yet, because the open it belongs to has not returned, is kept
-- for the notebook to take (_drain_early_kernel).

M._early_kernel = M._early_kernel or {}   -- sid -> { at, items = { { kind, p, from } } }
M._ready_seen = M._ready_seen or {}       -- kernel id -> kernel_ready, before its start result
M._ready_order = M._ready_order or {}
M._closed_sids = M._closed_sids or {}     -- sid -> true: a session this editor closed; what comes of it is dropped
M._closed_order = M._closed_order or {}


local function remember_bounded(map, order, key, value, max)
  if map[key] == nil then
    order[#order + 1] = key
    if #order > max then map[table.remove(order, 1)] = nil end
  end
  map[key] = value
end

-- a notice that came before its notebook: kept (at most 8 per session, 64
-- sessions, 60 s) until the open that owns it finishes
local function remember_early(kind, p, from)
  local sid = p.session_id
  if M._closed_sids[sid] then return end
  local now = vim.uv.hrtime() / 1e6
  local n = 0
  for k, e in pairs(M._early_kernel) do
    if now - e.at > 60000 then M._early_kernel[k] = nil else n = n + 1 end
  end
  local e = M._early_kernel[sid]
  if not e then
    if n >= 64 then return end
    e = { at = now, items = {} }
    M._early_kernel[sid] = e
  end
  if #e.items < 8 then e.items[#e.items + 1] = { kind = kind, p = p, from = from } end
end

-- the notices kept for session `sid` go to its notebook, in the order they came
function M._drain_early_kernel(sid)
  local e = M._early_kernel[sid]
  M._early_kernel[sid] = nil
  if not e then return end
  local handlers = {
    starting = M._on_kernel_starting, start_done = M._on_kernel_start_done, ready = M._on_kernel_ready }
  for _, it in ipairs(e.items) do
    local h = handlers[it.kind]
    if h then
      local ok, err = pcall(h, it.p, it.from)
      if not ok then Log.warn("kernel notice " .. it.kind .. ": " .. tostring(err)) end
    end
  end
end

-- a session this editor closes (a wipe, a reload, an open answered after its
-- wait ended, a name the open found taken): neither what was kept of it nor
-- what the backend still says of it (the end of a start it was running) is
-- kept
function M._forget_session(sid)
  M._early_kernel[sid] = nil
  remember_bounded(M._closed_sids, M._closed_order, sid, true, 64)
end

-- close `sid` on `cl`
function M._close_session(cl, sid)
  M._forget_session(sid)
  cl:call("close", { session_id = sid }, function() end)
end

local function spec_of(p)
  return { name = p.kernel_name, display_name = p.display_name, language = p.language, argv = p.argv }
end

-- the backend resolved the notebook's kernel: what and which interpreter, before
-- it is spawned
function M._on_kernel_starting(p, from)
  if type(p) ~= "table" or type(p.session_id) ~= "string" then return end
  local nb, why = owned_nb(p, from)
  if not nb then
    if why == "unknown" then remember_early("starting", p, from) end
    return
  end
  nb.kernel_spec = spec_of(p)
  flush_spec_waiters(nb)
end

-- The starts an open carried, by session id: { nb, waiter, client }, until
-- kernel_start_done (or the exit of their backend) ends them. Found by the
-- session, not through the open notebooks: a notebook closed while its start
-- runs still has that start end, so the starts that joined it are answered
-- and its mark is cleared.
M._carried = M._carried or {}

-- the carried start ended: the handler of that start gets what start_kernel's
-- reply would give it
function M._on_kernel_start_done(p, from)
  if type(p) ~= "table" or type(p.session_id) ~= "string" then return end
  local c = M._carried[p.session_id]
  if c and (from == nil or c.client == nil or c.client == from) then
    M._carried[p.session_id] = nil
    if c.nb._start_waiter == c.waiter then c.nb._start_waiter, c.nb._start_client = nil, nil end
    c.waiter(p.error, p.result)
    return
  end
  local nb, why = owned_nb(p, from)
  if not nb then
    if why == "unknown" then remember_early("start_done", p, from) end
    return
  end
  local waiter = nb._start_waiter
  nb._start_waiter, nb._start_client = nil, nil
  if waiter then waiter(p.error, p.result) end
end

-- the seam: the kernel of `nb` answered kernel_info and is idle
function M._kernel_became_ready(nb, p)
  nb.kernel_ready = true
  Log.info(("kernel ready: %s (idle %s ms after spawn)"):format(tostring(nb.kernel_id),
    tostring(type(p) == "table" and p.idle_ms or "?")))
end

function M._on_kernel_ready(p, from)
  if type(p) ~= "table" or type(p.session_id) ~= "string" or type(p.kernel_id) ~= "string" then return end
  local nb, why = owned_nb(p, from)
  if not nb then
    if why == "unknown" then remember_early("ready", p, from) end
    return
  end
  if nb.kernel_id == p.kernel_id then
    M._kernel_became_ready(nb, p)
  else
    -- the start's result has not come yet: it asks for this when it does
    remember_bounded(M._ready_seen, M._ready_order, p.kernel_id, p, 64)
  end
end

-- Starts the notebook's kernel. `kernel_name` names the kernelspec; none: the
-- notebook's own, or the project's environment (the backend's walk, for a
-- local notebook as for a remote one: auto_venv). A start with no
-- `kernel_name` while one is on its way (the open's own, the start key, the
-- API) sends nothing: it joins that start and gets its answer (a named start
-- replaces the kernel, so it always goes out, and so does a recovery's).
-- Every start, joined or not, is numbered twice: by nb._kernel_ask with the
-- stops (kernel_ask), for the joins, and by M._begin_start with the restarts
-- and the picker's starts, for whose outcome the user is told
-- (M._start_outcome).
-- opts (all optional; quiet, client and now are used by the recovery that
-- restarts a lost kernel):
--   quiet    no "kernel started" and no start error notify
--   client   the RPC client to start the kernel on (default: the notebook's)
--   now      sent at once (call_now): the restart's own start, the one the
--            kernel calls of the restored session wait for
--   carried  the open already asked the backend for this start (its
--            start_kernel param): nothing is sent, and the outcome comes with
--            kernel_start_done (M._on_kernel_start_done)
--   seq      the start's number, taken when it was decided on (the open's
--            own for a backend that does not carry it, the picker's): that
--            start is this one, never a join
--   on_done  called once, last, on every path, with (err, res): the backend's
--            reply when the kernel started, its error when it did not,
--            (nil, nil) when a kernel already runs, "no such notebook" when
--            there is none, and an error when the reply was dropped for a
--            notebook detached or closed meanwhile
function M.start_kernel(buf, kernel_name, opts)
  opts = type(opts) == "table" and opts or {}
  local on_done = type(opts.on_done) == "function" and opts.on_done or nil
  local nb = Notebook.get(buf)
  if not nb then
    if on_done then call_done(on_done, "no such notebook", nil) end
    return
  end
  -- the notebook's own buffer, also when called with 0 (the current one),
  -- since the reply may come while another buffer is current
  buf = nb.buf
  -- Don't auto-restart if a kernel is already running for this notebook.
  -- The auto-start in M.open could otherwise run multiple times (e.g.
  -- BufReadCmd re-firing) and orphan ipykernel processes.
  if nb.kernel_started and not kernel_name then
    if on_done then call_done(on_done, nil, nil) end
    return
  end
  -- Nor a second kernel while the first is on its way: it would replace it.
  -- A recovery's start always goes out: a start the user made while the
  -- notebook was detached waits behind it, held with the session's calls. So
  -- does a start made after a stop that came after the start on its way: that
  -- stop ends the kernel the start on its way gives, and this start is the
  -- one that gives the kernel.
  if nb.kernel_starting and not kernel_name and not opts.now and not opts.carried and not opts.seq
      and (nb._stop_ask or 0) < (nb._start_ask or 0) then
    if on_done then
      nb._start_waiters = nb._start_waiters or {}
      table.insert(nb._start_waiters, on_done)
    end
    return
  end
  local nb_lang = (nb.notebook_meta and nb.notebook_meta.language) or "python"
  -- The notebook's own backend: its remote for a remote notebook. A start the
  -- open carried asks nothing of it now (its result's work takes the live one).
  local cl = opts.client or (not opts.carried and M._nb_client(nb) or nil)
  nb.kernel_starting = true
  nb.kernel_ready, nb.kernel_id = nil, nil
  local ask = kernel_ask(nb)
  nb._start_ask = ask
  -- a start whose number was taken when it was decided on (the picker's)
  -- keeps that number
  local seq = opts.seq or M._begin_start(nb)
  -- A notebook detached after this call went out belongs to a recovery, which
  -- restarts its kernel and tells the user; this reply is then no news.
  local gen = nb._recover_gen
  local params = {
    session_id = nb.session_id,
    kernel_name = kernel_name,
    auto_venv = M.config.auto_venv ~= false,
  }
  -- The answer goes to this call's on_done and, once, to the starts that
  -- joined (D10): to all of them when this start is the last one on its way
  -- or its reply was dropped; a start made after it answers them otherwise.
  local function answer(err, res, dropped)
    if on_done then call_done(on_done, err, res) end
    if dropped or nb._start_ask == ask then
      local waiters = nb._start_waiters
      nb._start_waiters = nil
      for _, w in ipairs(waiters or {}) do call_done(w, err, res) end
    end
  end
  local function on_result(err, res)
    if nb._recover_gen ~= gen then
      Log.info("start_kernel: dropped the reply for a notebook detached meanwhile")
      answer(tostring(err or "detached"), nil, true)
      return
    end
    -- The notebook was closed or reopened while its kernel started. The
    -- backend has stopped that kernel; there is nothing left to report. The
    -- reply clears the mark first, as it does for a notebook that stays.
    if Notebook.get(nb.buf) ~= nb then
      if nb._start_ask == ask then nb.kernel_starting = nil end
      Log.info("start_kernel: dropped the reply for a notebook that was closed")
      answer(tostring(err or "closed"), nil, true)
      return
    end
    -- A start that a newer start of this editor replaced is no news: its
    -- error is not the user's to read, and once a newer outcome was told
    -- neither is its success (see M._begin_start)
    local outcome = M._start_outcome(nb, seq)
    if outcome == "gone" or (err and outcome == "older") then
      answer(err and tostring(err) or nil, err == nil and res or nil)
      return
    end
    M._start_told(nb, seq)
    if outcome == "newest" then nb.kernel_starting = nil end
    if err then
      -- Surfaced by a later "kernel not started". A line of the editor's own
      -- is no start that failed: nothing was tried, and that run may come when
      -- the backend is back. The start's one line names the way out (the
      -- kernel picker), and a default start that found no kernel offers it.
      if own_line(err) then
        if not opts.quiet then
          M._call_failed(nb.alias, "start_kernel", err, cl, { line = "start_kernel: " .. tostring(err) })
        end
      elseif opts.quiet then
        nb.kernel_error = tostring(err)
      else
        M._start_failed(nb, err, { default = kernel_name == nil })
      end
      if outcome == "newest" then
        flush_spec_waiters(nb)
        M._fail_pending_runs(nb)
      end
      api_tell("_on_notebook_failed", nb.buf, tostring(err), "start")
      answer(tostring(err), nil)
      return
    end
    -- A start held behind the restart's kernel start found, as it went out,
    -- that the kernel runs: nothing was sent, so nothing is said and the
    -- kernel is the one that runs (D51)
    if type(res) == "table" and res.skipped then
      Log.info("start_kernel: not sent, the notebook's kernel was running when the held start was released")
      if outcome == "newest" then
        flush_spec_waiters(nb)
        M._flush_pending_runs(nb)
      end
      answer(nil, nil)
      return
    end
    nb.kernel_error = nil
    nb.kernel_started = true
    -- the language of the kernel that started is the footers' label (a reply without
    -- one, from an older backend, keeps the earlier label)
    if type(res.language) == "string" and res.language ~= "" then
      local was = Notebook.language_label(nb)
      nb.kernel_language = res.language
      -- a kernel of another language than the file's changes the code view
      -- (the IPython rules apply to Python only): tell the servers
      if Notebook.language_label(nb) ~= was then
        pcall(function() require("jupynvim.lsp").refresh(nb.buf) end)
      end
    end
    nb._kernel_up = ask
    -- what a recovery asks for again to restart this kernel
    nb._kernel_req = { name = kernel_name }
    if outcome == "newest" then
      nb.kernel_id = res.kernel_id
      if type(res.argv) == "table" then
        nb.kernel_spec = { name = res.kernel_name, language = res.language, argv = res.argv }
      end
    end
    flush_spec_waiters(nb)
    local seen = res.kernel_id and M._ready_seen[res.kernel_id]
    if seen and outcome == "newest" then
      M._ready_seen[res.kernel_id] = nil
      M._kernel_became_ready(nb, seen)
    end
    -- What follows is news for the user and the language server. An error in
    -- it is logged and goes no further: the kernel is up, and the caller (a
    -- recovery that holds the kernel calls of a restored session until this
    -- reply is done) must hear that.
    local done_ok, done_err = pcall(function()
      if not opts.quiet then
        vim.notify("jupynvim: kernel '" .. (res.kernel_name or "?") .. "' started" .. replaced_note(res), vim.log.levels.INFO)
      end
      -- Gate on the kernel that actually started. After a picker switch it is
      -- not the language the notebook was opened with, and older backends that
      -- do not report it get a guess from the kernel name.
      local lang = (type(res.language) == "string" and res.language ~= "") and res.language:lower()
        or ((res.kernel_name or ""):lower():find("python") and "python")
        or nb_lang
      local rcl = cl or M._live_client(nb)
      -- Auto-inject inline plotting for python kernels (silent, no output). The
      -- runs that waited for this start go to the kernel after it, once the
      -- backend took it: the first of them may be the one that imports
      -- matplotlib, which reads the setup when it is imported.
      local function send_waiting()
        if outcome == "newest" and Notebook.get(buf) == nb and nb._start_seq == seq then
          M._flush_pending_runs(nb)
        end
      end
      if lang == "python" and rcl then
        -- call_now: a recovery holds the kernel calls of a restored session
        -- until its kernel is up, and this one must go ahead of them
        local send = rcl.call_now or rcl.call
        send(rcl, "execute_silent", { session_id = nb.session_id, code = M._INLINE_PLOTS }, send_waiting)
      else
        send_waiting()
      end
      -- Tell the LSP about the kernel's interpreter so import resolution
      -- matches what `pip list` in that env reports (sync_kernel_python).
      -- Phase 6 (remote LSP relay) will be the right path for remote.
      local function sync_python(py) sync_kernel_python(nb, py) end
      if not nb.alias and lang == "python" then
        -- argv[1] is the interpreter: ["/path/to/python", "-m", "ipykernel_launcher", ...]
        if type(res.argv) == "table" and res.argv[1] then
          sync_python(res.argv[1])
        elseif rcl then
          -- a backend too old to report argv
          rcl:call("list_kernels", {}, function(_, kernels)
            for _, k in ipairs(kernels or {}) do
              if k.name == res.kernel_name and k.argv and k.argv[1] then
                sync_python(k.argv[1])
                return
              end
            end
          end)
        end
      end
      -- the other servers of the notebook (Julia, R) learn the kernel's environment
      pcall(function() require("jupynvim.lsp").on_kernel(nb.buf, nb, res) end)
      Render.refresh(nb, vim.fn.bufwinid(buf))
    end)
    if not done_ok then
      Log.error("start_kernel: after the kernel started: " .. tostring(done_err))
    end
    answer(nil, res)
  end
  if opts.carried then
    local live = M._live_client(nb)
    nb._start_waiter, nb._start_client = on_result, live
    M._carried[nb.session_id] = { nb = nb, waiter = on_result, client = live }
    return
  end
  if opts.now then
    cl:call_now("start_kernel", params, on_result)
  elseif kernel_name == nil then
    -- the backend's start_kernel replaces a running kernel: a plain start that
    -- waits behind a hold is asked again as the hold releases it (D51)
    cl:call_checked("start_kernel", params, on_result, function()
      if nb.kernel_started ~= true or Notebook.get(nb.buf) ~= nb then return false end
      -- a stop made before this start that is not out yet goes ahead of it and
      -- stops that kernel: the start is then the one that gives a kernel
      for stop_ask in pairs(nb._stops_out or {}) do
        if stop_ask < ask then return false end
      end
      return true
    end)
  else
    cl:call("start_kernel", params, on_result)
  end
end

function M.stop_kernel(buf)
  local nb = Notebook.get(buf)
  if not nb then return end
  nb.kernel_started = false
  -- A recovery restarts the kernel the notebook had, and this kernel is being
  -- stopped: what the restore reads must say so (a stop made before its
  -- answer, or while its kernel starts, holds).
  nb.had_kernel = nil
  nb.kernel_ready, nb.kernel_id = nil, nil
  M._release_pending(nb, true)
  local epoch = nb.epoch
  local ask = kernel_ask(nb)
  -- the stops not answered yet, by their number: a plain start held behind one
  -- is asked, as it goes out, whether this stop comes before it (M.start_kernel)
  nb._stops_out = nb._stops_out or {}
  nb._stops_out[ask] = true
  -- the last stop's number: a plain start made after it never joins a start
  -- made before it (M.start_kernel)
  nb._stop_ask = ask
  local cl = M._nb_client(nb)
  cl:call("stop_kernel", { session_id = nb.session_id }, function(err)
    nb._stops_out[ask] = nil
    nb:retired(epoch)
    if err then
      M._call_failed(nb.alias, "stop", err, cl, { line = "stop: " .. tostring(err) })
      return
    end
    -- The kernel is stopped, unless a start made after this stop has been
    -- answered already: a stop held behind a restart's kernel start is
    -- answered after that start's answer set the flag, and a stop and a later
    -- start are answered in either order.
    if (nb._kernel_up or 0) < ask then nb.kernel_started = false end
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
  -- the runs that wait for a start are released with the rest: the cells'
  -- queued marks go below, and the entries never run
  nb._pending_runs = nil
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
-- Returns the notebooks bound to the client, gathered in the same walk: the
-- exit handler hands them to M._backend_exited, so one exit walks the open
-- notebooks once.
function M._release_client_cells(client)
  -- A start an open carried tells its end by a notice that will not come.
  -- It ends as a start whose reply the exit dropped does: after the exit is
  -- handled, so a recovery that detached the notebook meanwhile takes the
  -- start over (the notebook still counts as starting when it is detached).
  -- A notebook closed meanwhile has its start end the same way.
  for sid, c in pairs(M._carried) do
    if c.client == client then
      M._carried[sid] = nil
      if c.nb._start_waiter == c.waiter then c.nb._start_waiter, c.nb._start_client = nil, nil end
      vim.schedule(function()
        local ok, err = pcall(c.waiter, "backend exited")
        if not ok then Log.warn("ending a carried start: " .. tostring(err)) end
      end)
    end
  end
  local bound = {}
  for _, nb in pairs(Notebook.all()) do
    if nb.exec_clients and nb.exec_clients[client] then
      nb.exec_clients[client] = nil
      M._release_pending(nb)
    end
    if M._bound_to(nb, client) then bound[#bound + 1] = nb end
  end
  return bound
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
      nb.kernel_ready, nb.kernel_id = nil, nil
      M._release_pending(nb)
      vim.notify("jupynvim: the kernel died; :JupynvimRestart starts a new one", vim.log.levels.WARN)
      return
    end
  end
end

-- An interrupt made while the notebook's kernel calls are held (its backend is
-- being replaced, or the restored session's kernel is starting) takes back the
-- runs made before it that have not gone to the backend and is not sent: a
-- sent one is written in the same turn as those runs and reaches the kernel
-- before the cell starts, which ignores an interrupt while it is idle, so the
-- cell would run to its end. A run made after it runs. Every sender of an
-- "execute" (M.run_cell and run_chain, which M.run_all, M.run_above and
-- M.run_below use) reads the count and does not queue a run made before it.
-- `opts.on_done(err, reply)` is called once on every path ("no such notebook",
-- the backend's error, or the reply; nil and nil for one that is not sent,
-- from the main loop).
function M.interrupt_kernel(buf, opts)
  local on_done = type(opts) == "table" and type(opts.on_done) == "function" and opts.on_done or nil
  local nb = Notebook.get(buf)
  if not nb then
    if on_done then call_done(on_done, "no such notebook") end
    return
  end
  -- The runs that wait in the editor for a start in flight (the open's own
  -- start, a restart: queue_run) are taken back as the held ones are below:
  -- none of them runs, their cells show what they showed before. While the
  -- start is in flight no run has reached a kernel, so a run whose source is
  -- still being answered, and a chain, are taken back too (the count run_cell
  -- and run_chain read). Once the start succeeded, the entry being sent has
  -- reached the kernel and the interrupt below is for it; the entries behind
  -- it are taken back.
  if nb.kernel_starting and not nb.kernel_started then nb._interrupts = (nb._interrupts or 0) + 1 end
  local waiting = M._take_back_pending_runs(nb)
  if waiting > 0 then Log.info(("interrupt_kernel: %d run(s) that waited for the kernel's start taken back"):format(waiting)) end
  local cl = M._nb_client(nb)
  local d = nb.detached
  if (d and not d.blocked) or cl:held_kernel(nb.session_id) then
    nb._interrupts = (nb._interrupts or 0) + 1
    local n = cl:take_back(nb.session_id, "execute", RPC.TAKEN_BACK)
    Log.info(("interrupt_kernel: the kernel calls are held; not sent, %d held run(s) taken back"):format(n))
    if on_done then vim.schedule(function() call_done(on_done, nil, nil) end) end
    return
  end
  cl:call("interrupt_kernel", { session_id = nb.session_id }, function(err, res)
    if err then M._call_failed(nb.alias, "interrupt", err, cl, { line = "interrupt: " .. tostring(err) }) end
    if on_done then call_done(on_done, err and tostring(err) or nil, res) end
  end)
end

-- What the user is told when the backend's clear_outputs / clear_cell_output
-- fails. The rebuild hint is for a backend that does not know the method; any
-- other error (a blocked notebook's line, a refused restore, a session the
-- backend lost) follows M._call_failed, at WARN.
local function clear_failed(nb, cl, method, err)
  vim.schedule(function()
    local msg = tostring(err)
    if msg:find("unknown method", 1, true) then
      M._say_own(("jupynvim: backend doesn't support %s yet; rebuild with `cargo build --release`"):format(method),
        vim.log.levels.WARN)
    else
      M._call_failed(nb.alias, method, msg, cl, {
        line = "jupynvim: " .. method .. ": " .. msg, level = vim.log.levels.WARN })
    end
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
  local cl = M._nb_client(nb)
  cl:call("clear_outputs", { session_id = nb.session_id }, function(err)
    if err then clear_failed(nb, cl, "clear_outputs", err) end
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
  local cl = M._nb_client(nb)
  cl:call("clear_cell_output",
    { session_id = nb.session_id, cell_id = cell.id }, function(err)
    if err then clear_failed(nb, cl, "clear_cell_output", err) end
  end)
end

-- `opts.on_done(err, reply)` is called once on every path ("no such notebook",
-- an error when the reply was dropped for a notebook detached or closed
-- meanwhile, the backend's error, or the reply).
function M.restart_kernel(buf, opts)
  local on_done = type(opts) == "table" and type(opts.on_done) == "function" and opts.on_done or nil
  local nb = Notebook.get(buf)
  if not nb then
    if on_done then call_done(on_done, "no such notebook") end
    return
  end
  -- before anything is set: a remote backend that has to be respawned can
  -- raise here, and no start would end the one marked in flight below
  local cl = M._nb_client(nb)
  local gen = nb._recover_gen
  -- the backend stops the old kernel before starting the new one, so the
  -- pending executions are gone whether or not the start succeeds
  M._release_pending(nb, true)
  local epoch = nb.epoch
  -- a restart is a kernel start too: a start still in flight is older now.
  -- The kernel the notebook had is stopped, and runs asked for until the new
  -- one is up wait for it.
  local seq = M._begin_start(nb)
  local was_started = nb.kernel_started
  nb.kernel_ready, nb.kernel_id = nil, nil
  nb.kernel_started = false
  nb.kernel_starting = true
  cl:call("restart_kernel", { session_id = nb.session_id }, function(err, res)
    -- the stop part was answered either way
    nb:retired(epoch)
    -- Detached after the call went out: the recovery restarts that kernel and
    -- tells the user.
    if nb._recover_gen ~= gen then
      Log.info("restart_kernel: dropped the reply for a notebook detached meanwhile")
      if on_done then call_done(on_done, tostring(err or "detached")) end
      return
    end
    -- The notebook was closed or reopened while the kernel restarted; nothing
    -- is left to report.
    if Notebook.get(nb.buf) ~= nb then
      Log.info("restart_kernel: dropped the reply for a notebook that was closed")
      if on_done then call_done(on_done, tostring(err or "closed")) end
      return
    end
    local outcome = M._start_outcome(nb, seq)
    if outcome == "gone" or (err and outcome == "older") then
      if on_done then call_done(on_done, err and tostring(err) or nil, err == nil and res or nil) end
      return
    end
    M._start_told(nb, seq)
    -- the start this restart replaced set it and is not told any more
    if outcome == "newest" then nb.kernel_starting = nil end
    if err then
      -- The old kernel was stopped and no new one started: the notebook has
      -- none, so the start key starts one, and a run tells why there is none.
      -- A line of the editor's own is no restart that failed: nothing was
      -- tried, and the kernel the notebook had is as it was.
      if own_line(err) then
        nb.kernel_started = was_started
        M._call_failed(nb.alias, "restart", err, cl, { line = "restart: " .. tostring(err) })
      else
        M._start_failed(nb, err, { prefix = "restart", default = true, client = cl })
      end
      if outcome == "newest" then
        flush_spec_waiters(nb)
        M._fail_pending_runs(nb)
      end
      api_tell("_on_notebook_failed", nb.buf, tostring(err), "restart")
      if on_done then call_done(on_done, tostring(err)) end
      return
    end
    -- The backend answers after the new kernel is up, whatever stopped the old
    -- one (a stop, a death): the notebook has a kernel again, and no error of
    -- an earlier start is left to be quoted by a later "kernel not started".
    -- With the flag still false after a death or a stop, the start key on the
    -- running kernel would start a second one that replaces it and loses its
    -- variables, and a recovery would not start the kernel again.
    nb.kernel_started = true
    nb.kernel_error = nil
    if type(res) == "table" and type(res.language) == "string" and res.language ~= "" then
      local was = Notebook.language_label(nb)
      nb.kernel_language = res.language
      -- a kernel of another language than the file's changes the code view
      -- (the IPython rules apply to Python only): tell the servers
      if Notebook.language_label(nb) ~= was then
        pcall(function() require("jupynvim.lsp").refresh(nb.buf) end)
      end
    end
    if outcome == "newest" then
      -- the new kernel: its id, and its readiness when that came first
      if type(res) == "table" then
        nb.kernel_id = res.kernel_id
        if type(res.argv) == "table" then
          nb.kernel_spec = { name = res.kernel_name, language = res.language, argv = res.argv }
        end
        local seen = res.kernel_id and M._ready_seen[res.kernel_id]
        if seen then
          M._ready_seen[res.kernel_id] = nil
          M._kernel_became_ready(nb, seen)
        end
      end
      -- whoever waited for the spec of the kernel in flight goes on
      flush_spec_waiters(nb)
    end
    -- the language servers of the notebook learn the kernel that came up: a
    -- Python server its interpreter, a Julia or R server its environment
    pcall(function()
      if type(res) == "table" and not nb.alias and tostring(res.language or ""):lower() == "python"
         and type(res.argv) == "table" and type(res.argv[1]) == "string" then
        sync_kernel_python(nb, res.argv[1])
      end
      require("jupynvim.lsp").on_kernel(nb.buf, nb, res)
    end)
    local replaced = replaced_note(res)
    if replaced == "" then
      vim.notify("jupynvim: kernel restarted", vim.log.levels.INFO)
    else
      vim.notify("jupynvim: kernel '" .. tostring(res.kernel_name) .. "' restarted" .. replaced, vim.log.levels.INFO)
    end
    if outcome == "newest" then M._flush_pending_runs(nb) end
    if on_done then call_done(on_done, nil, res) end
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
    if err then
      M._call_failed(nb and nb.alias, "list_kernels", err, cl, { line = "list_kernels: " .. tostring(err) })
      return
    end
    vim.ui.select(kernels, {
      prompt = "Select kernel:",
      format_item = function(k)
        local label = k.display_name .. "  (" .. k.name .. ")"
        -- an interpreter that cannot be found: said where it is picked
        if type(k.broken) == "table" then
          label = label .. "  [broken: " .. tostring(k.broken.path) .. " is " .. tostring(k.broken.reason) .. "]"
        end
        return label
      end,
    }, function(choice)
      if not choice then return end
      -- A kernel that cannot start is refused with the line its start would
      -- fail with; the kernel that runs is left alone.
      if type(choice.broken) == "table" then
        vim.notify(M._start_error_line("kernel '" .. choice.name .. "' cannot start: " .. broken_why(choice.broken)),
          vim.log.levels.WARN)
        return
      end
      -- The picked kernel's start is in flight from here: the stop comes
      -- first and the start 200 ms later, and a run asked for in between
      -- waits for it (a start in flight before the pick is older now). The
      -- start keeps the number taken here.
      local pnb = Notebook.get(buf)
      local seq
      if pnb then
        -- the notebook's own buffer: the picker may have been asked for 0
        buf = pnb.buf
        seq = M._begin_start(pnb)
        pnb.kernel_starting = true
      end
      M.stop_kernel(buf)
      vim.defer_fn(function() M._start_marked(buf, choice.name, seq) end, 200)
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
-- to a file. The type is the one the image shows as (Image.first_image).
function M.save_image(buf, path)
  local nb = Notebook.get(buf)
  if not nb then return end
  M._sync_model(nb)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local cell_id = nb:cell_at_line(lnum)
  if not cell_id then return end
  local cell = nb:get_cell(cell_id)
  if not cell then return end

  -- Every image in the cell, each as { src, enc, mime, label }. A code cell
  -- can hold several (two plt.show() calls), so more than one asks which.
  local found = {}
  if cell.cell_type == "markdown" then
    for _, im in ipairs(require("jupynvim.notebook.embedded").list_images(cell.id) or {}) do
      -- a data URI is base64 text, whatever its type
      found[#found + 1] = { src = im.b64, enc = im.enc or "base64", mime = im.mime or "image/png",
                            label = ("image %d%s"):format(im.idx, im.alt ~= "" and (": " .. im.alt) or "") }
    end
  end
  if #found == 0 then
    -- One fixed preference (Image.MIMES), never pairs() order: an output
    -- carrying both png and svg once picked either, run to run. An output's
    -- value is the image's bytes, or an svg's XML, and is written as it is.
    for _, o in ipairs(cell.outputs or {}) do
      local d = (o.output_type == "execute_result" or o.output_type == "display_data") and o.data or nil
      local k, v = Image.first_image(d)
      if k then
        found[#found + 1] = { src = v, mime = k, label = ("output image %d (%s)"):format(#found + 1, k), buf = buf }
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
  local mime = img.mime
  local ext = ({ ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/gif"] = "gif",
           ["image/svg+xml"] = "svg", ["image/webp"] = "webp", ["image/bmp"] = "bmp" })[mime] or "png"

  if not path or path == "" then
    local default = string.format("./jupynvim_%s.%s", cell.id:sub(1, 8), ext)
    path = vim.fn.input({ prompt = "Save image as: ", default = default, completion = "file" })
    if path == "" then return end
  end
  path = vim.fn.fnamemodify(path, ":p")

  -- an image the open sent as its box (a stand-in) whose bytes have not come
  -- yet: they are fetched from the notebook's backend first, and written as
  -- they come
  if Image.is_lazy(img.src) then
    require("jupynvim.notebook.image_fetch").get(img.buf, img.src, function(bytes, why)
      if not bytes then
        vim.notify("jupynvim: failed to read the image from the backend: " .. tostring(why), vim.log.levels.ERROR)
        return
      end
      M._write_image(cell, { src = bytes, mime = mime }, path)
    end)
    return
  end
  local raw = Image.bytes_of(img.src, img.enc)
  if not raw then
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
  elseif not vim.bo[buf].modified then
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
      if d and Image.first_image(d) then return true end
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

-- The library that builds output rows became usable: the rows are the same as the Lua
-- builder made, but now they have colors. Every notebook draws again (the text is the
-- same, so nothing is written), and the dim colors follow the canvas the palette derived.
function M._on_outtext_ready()
  for _, nb in pairs(Notebook.all()) do
    if vim.api.nvim_buf_is_valid(nb.buf) then Render.refresh(nb, vim.fn.bufwinid(nb.buf)) end
  end
  pcall(function()
    require("jupynvim.palette").when_ready(function()
      pcall(require("jupynvim.notebook.ansi").redefine)
    end)
  end)
end

-- Docs of output records arrived (once per main loop tick): the spans a doc holds are
-- read when the decoration provider draws a row, so the windows that show a notebook
-- draw again, in the notebook's next frame. No text changes.
function M._on_outtext_doc()
  for _, nb in pairs(Notebook.all()) do
    if vim.api.nvim_buf_is_valid(nb.buf) then Frame.request(nb, { repaint = true }) end
  end
end

-- Hands the open of a notebook that a read started on to `fn`, so that it runs before Neovim
-- paints again. No frame then shows what the read leaves in the buffer (its blank rows, an
-- empty buffer, the empty buffer of a jupynvim:// URI), and a notebook read again goes from
-- its old frames to its new ones. SafeState comes once the reading command is done and just
-- before the main loop paints and waits for a key. It is nested, so FileType and the other
-- events of the open fire as they do in a scheduled function. A read inside an event
-- callback (a timer, a scheduled function, a request from another process) reaches no
-- SafeState before the loop runs what is queued, so the same function is scheduled too:
-- whichever comes first runs it, once.
local function after_read(fn)
  local done, id = false, nil
  local function run()
    if done then return end
    done = true
    if id then pcall(vim.api.nvim_del_autocmd, id) end
    fn()
  end
  id = vim.api.nvim_create_autocmd("SafeState", {
    once = true, nested = true,
    callback = function() run() end,
  })
  vim.schedule(run)
end

function M.setup(opts)
  -- First, so the guard is watching before anything else here runs hot Lua:
  -- a process whose LuaJIT cannot allocate machine code is turned to the
  -- interpreter (lua/jupynvim/startup/jitguard.lua).
  require("jupynvim.startup.jitguard").install()
  M.config = deep_merge(M.config, opts or {})
  Notebook.max_output_lines = M.config.max_output_lines or 0
  Log.set_level(M.config.log_level)
  Render.setup_highlights()
  -- ANSI colors in outputs: the decoration provider, and the two things the output
  -- builder tells us (the library became usable; docs arrived). Neither loads the library.
  require("jupynvim.notebook.ansi").setup()
  OT.on_ready(M._on_outtext_ready)
  OT.on_doc(M._on_outtext_doc)
  Notice.setup_highlights()
  require("jupynvim.palette").setup(M.config.palette)
  -- A `:colorscheme` runs `hi clear`, wiping our groups (and the
  -- JupynvimOutputText -> Normal link). Re-establish them on every
  -- colorscheme change so output text never falls back to a stale color.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("jupynvim_colors", { clear = true }),
    callback = function()
      pcall(Render.setup_highlights)
      pcall(Notice.setup_highlights)
    end,
  })
  -- The window the cursor entered last, for a notebook's place (its BufEnter
  -- autocmd in M._attach_autocmds): nvim_win_set_buf and nvim_win_call make
  -- another window current for a moment, as a picker's preview does, and
  -- nvim_win_set_buf fires the buffer's BufEnter there, but neither fires
  -- WinEnter. The first window gets no WinEnter, and a load on demand can run
  -- this with the cursor in any window: the current one counts as entered.
  M._entered_win = vim.api.nvim_get_current_win()
  vim.api.nvim_create_autocmd("WinEnter", {
    group = vim.api.nvim_create_augroup("jupynvim_entered_win", { clear = true }),
    callback = function() M._entered_win = vim.api.nvim_get_current_win() end,
  })
  -- when Neovim entered, for an open that ends while it still starts (M._starting_up)
  if vim.v.vim_did_enter == 0 then
    vim.api.nvim_create_autocmd("VimEnter", {
      group = vim.api.nvim_create_augroup("jupynvim_entered_at", { clear = true }),
      once = true,
      callback = function() M._entered_at = vim.uv.hrtime() end,
    })
  end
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
  -- SVGs whose HTML the built-in renderer does not draw go to the web
  -- engine, drawn as a browser draws an image. Registering starts nothing:
  -- the engine starts on the first SVG that needs it.
  if Image.set_svg_renderer then
    Image.set_svg_renderer(function(svg, w, h, cb)
      return require("jupynvim.web").render_svg(svg, w, h, cb)
    end)
  end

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
      -- The buffer no longer holds the notebook: until the read ends, nothing
      -- takes the model from it or draws over it.
      if prev then prev.reloading = true end
      -- Pre-populate the buffer with the on-disk file's line count of empty
      -- placeholder lines BEFORE handing M.open on. Plugins that grep the
      -- raw .ipynb json and then call nvim_win_set_cursor on a matched line
      -- (snacks.nvim picker, telescope grep_string, etc.) fire immediately
      -- after BufReadCmd, inside the reading command and so before the open
      -- below runs. Without placeholders the buffer is empty and the cursor
      -- set fails with "Cursor position outside buffer". M.open then
      -- overwrites with rendered cells. The lines are counted in C, with no
      -- Lua string of the file (a notebook of plots is megabytes of base64).
      do
        local count = require("jupynvim.notebook.linecount").count(abs) or 0
        if count > 0 then
          local lines = {}
          for _ = 1, count do lines[#lines + 1] = "" end
          -- cell command mode locks the buffer, and :e! keeps the lock; the
          -- open or the put back that ends the read sets it again
          vim.bo[args.buf].modifiable = true
          -- The frames of a notebook read again (:e!) must not stay on these
          -- blank rows: the screen would show them, in the stretch before the
          -- open fills the buffer, as a frame of boxes and image rows with no text.
          if prev then
            for _, ns in ipairs({ prev.border_ns, prev.output_ns, prev.image_ns }) do
              pcall(vim.api.nvim_buf_clear_namespace, args.buf, ns, 0, -1)
            end
          end
          -- not an undo step: the open drops the history it finds, and a
          -- step left here would count in the tree the open reports
          local prev = vim.bo[args.buf].undolevels
          vim.bo[args.buf].undolevels = -1
          pcall(vim.api.nvim_buf_set_lines, args.buf, 0, -1, false, lines)
          vim.bo[args.buf].undolevels = prev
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
      after_read(function()
        local ok, res = pcall(M.open, own and prev.path or abs, { force = force, alias = alias })
        -- a remote open still waiting for its answer puts the notebook back
        -- itself when it ends with no notebook
        if prev and Notebook.get(b) == prev and not M._open_replacing(prev) then M._put_back(prev) end
        if not ok then error(res, 0) end
      end)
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
      after_read(function() M.open(abs) end)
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
      -- Notebook: hand off to the notebook open flow. The notebook flow
      -- creates its own buffer (named with the remote path), so the empty
      -- URI buffer we just created is wiped once it has opened; otherwise
      -- we get an orphan "jupynvim://..." buffer alongside the notebook.
      -- The open reaches the backend itself and never waits for it: this
      -- handler starts none (the placeholder is on screen first).
      if path:sub(-6) == ".ipynb" then
        local uri_buf = args.buf
        after_read(function()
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
            M._activate_remote(alias)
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
          M._call_failed(alias, "fs_read", err, client)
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

  -- A Vimscript command for the same reason as the notebook's (M._bufwrite).
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group,
    pattern = "jupynvim://*",
    command = "if !v:lua.require'jupynvim'._bufwrite(expand('<abuf>') + 0, 'remote') | call interrupt() | endif",
  })

  -- Guard: Neovim 0.11's vim.lsp auto-enable may try to attach the user's
  -- LOCAL language servers to a jupynvim:// buffer (same filetype). Those
  -- can't read the remote file and would duplicate our relay. Detach any
  -- non-jupynvim client from a jupynvim:// buffer; our relay clients are
  -- named "jupynvim:..." and are kept.
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      -- (the buffer's own name: a notebook of a remote goes by its address while its save events run, and a
      -- language server that attaches then is a notebook's, not a jupynvim:// file's)
      local name = M._file_name(args.buf)
      if not name:match("^jupynvim://") then return end
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if client and not client.name:match("^jupynvim:") then
        require("jupynvim.lsp").detach(args.buf, args.data.client_id)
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

  -- :JupynvimWeb status | stop | install: the offscreen web engine's state
  -- in one line, stop its helper now (the next render starts a new one), or
  -- fetch the pinned headless Chrome in the background (for a machine where
  -- no system engine runs; its SHA-256 is checked before it is unpacked).
  -- It loads jupynvim.web only when run.
  local web_subs = { "status", "stop", "install" }
  vim.api.nvim_create_user_command("JupynvimWeb", function(o)
    local sub = o.fargs[1] or "status"
    local web = require("jupynvim.web")
    if sub == "status" then
      vim.api.nvim_echo({ { web.status_line() } }, true, {})
    elseif sub == "stop" then
      -- the state first: it loads nothing, and tells whether a helper ran
      local before = web.state()
      local ran = type(before.pid) == "number" or before.state == "running" or before.state == "starting"
      local stopped = web.stop()
      vim.api.nvim_echo({ { (stopped and ran) and "jupynvim web: stopped" or "jupynvim web: not running" } }, true, {})
    elseif sub == "install" then
      web.install_chrome()
    else
      vim.notify("jupynvim: :JupynvimWeb status, stop or install", vim.log.levels.WARN)
    end
  end, {
    nargs = "?",
    complete = function(lead)
      return vim.tbl_filter(function(s) return s:sub(1, #lead) == lead end, web_subs)
    end,
    desc = "jupynvim: the web engine's state (status), stop its helper (stop), or fetch headless Chrome (install)",
  })
end

return M
