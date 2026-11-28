-- The :Jupynvim* user commands. Registered from setup() via install(M) so the
-- command bodies stay next to each other instead of trailing 500 lines off the
-- end of setup.

local Notebook = require("jupynvim.notebook")
local Render   = require("jupynvim.notebook.render")

local Commands = {}

function Commands.install(M, Image)
  -- :JupynvimGrep <alias> <pattern>: ripgrep-equivalent on remote.
  -- Populates the quickfix list with matches. Uses the search RPC (ignore +
  -- regex on the backend, no remote ripgrep binary required). Search root
  -- defaults to the remote home; pass `:JupynvimGrep alias pattern path` to
  -- scope it.
  vim.api.nvim_create_user_command("JupynvimGrep", function(o)
    local parts = vim.split(o.args, " ", { trimempty = true })
    if #parts < 2 then
      vim.notify("usage: :JupynvimGrep <alias> <pattern> [<path>]", vim.log.levels.WARN)
      return
    end
    local alias = parts[1]
    local pattern = parts[2]
    local path = parts[3] or "~"
    local client = M.client_for(alias)
    -- a backend already gone has said why, and that stays the last line
    if not client.dead then vim.notify("jupynvim: searching " .. alias .. ":" .. path .. " for " .. pattern) end
    client:call("search", { path = path, pattern = pattern }, function(err, res)
      if err then
        M._call_failed(alias, "search", err, client)
        return
      end
      vim.schedule(function()
        local qf = {}
        for _, m in ipairs(res.matches or {}) do
          table.insert(qf, {
            filename = "jupynvim://" .. alias .. m.path,
            lnum = m.line,
            col = m.col,
            text = m.text,
          })
        end
        vim.fn.setqflist({}, "r", {
          title = string.format("jupynvim %s:%s `%s`", alias, path, pattern),
          items = qf,
        })
        local msg = string.format("found %d matches%s", #qf, res.truncated and " (truncated)" or "")
        vim.notify(msg, vim.log.levels.INFO)
        if #qf > 0 then vim.cmd("copen") end
      end)
    end)
  end, {
    nargs = "+",
    complete = function(_, line)
      local words = vim.split(line, " ", { trimempty = true })
      if #words <= 2 then
        local names = {}
        for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
        return names
      end
      return {}
    end,
  })

  -- :JupynvimTerm <alias>: open a PTY-backed remote shell in a split.
  -- :JupynvimTerm [alias] [below|left|right|tab]
  --   Opens a plain remote shell. With a position it's an extra terminal
  --   alongside the <C-/> one (e.g. `:JupynvimTerm psc right` for a second
  --   shell on the right to use however you like); bare form opens/uses the
  --   primary <C-/> terminal.
  vim.api.nvim_create_user_command("JupynvimTerm", function(o)
    local parts = vim.split(o.args or "", "%s+", { trimempty = true })
    local alias = parts[1] or M._active_alias
    if not alias or alias == "" then
      vim.notify("usage: :JupynvimTerm <alias> [below|left|right|tab]", vim.log.levels.WARN)
      return
    end
    local positions = { below = true, left = true, right = true, tab = true }
    local split = (parts[2] and positions[parts[2]]) and parts[2] or "below"
    require("jupynvim.remote.term").toggle(alias, { split = split })
  end, {
    nargs = "*",
    complete = function(_, line)
      local words = vim.split(line, "%s+", { trimempty = true })
      if #words <= 2 then
        local names = {}
        for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
        return names
      elseif #words == 3 then
        return { "below", "left", "right", "tab" }
      end
      return {}
    end,
  })

  -- :JupynvimEdit <alias>:<path>: convenience wrapper for opening a remote
  -- file. Equivalent to `:e jupynvim://<alias>/<path>` (which also works).
  -- That holds for an absolute <path> and for ~/name. A relative name is read
  -- under the remote's home, as :JupynvimOpenRemote reads it; the URI form
  -- would read it under /.
  vim.api.nvim_create_user_command("JupynvimEdit", function(o)
    local alias, path = o.args:match("^([^:]+):(.+)$")
    if not alias or not path then
      vim.notify("usage: :JupynvimEdit <alias>:<path>", vim.log.levels.WARN)
      return
    end
    -- a relative name and ~/name are under the remote's home, as for
    -- :JupynvimOpenRemote; an absolute one is kept; ~user/name is refused
    local rpath, rerr = M._remote_path(path)
    if not rpath then
      vim.notify("jupynvim: " .. rerr, vim.log.levels.ERROR)
      return
    end
    -- a text file by the name the explorer gives it (its absolute path); a
    -- notebook is named by M.open when the URI is read. A backend that did
    -- not answer for the name would make the read wait as long again.
    if rpath:sub(-6) ~= ".ipynb" then
      local nerr
      rpath, nerr = M._remote_name(alias, rpath)
      if nerr == "timeout" then
        vim.notify("jupynvim: " .. alias .. " did not answer (timeout)", vim.log.levels.ERROR)
        return
      end
    end
    -- escaped: % and # in a remote name are part of it, not the current
    -- and alternate file names (and | is not a command separator)
    vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://" .. alias .. rpath))
  end, {
    nargs = 1,
    complete = function(_, line)
      local words = vim.split(line, " ", { trimempty = true })
      if #words <= 2 and not line:find(":") then
        local names = {}
        for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
        return names
      end
      return {}
    end,
  })

  vim.api.nvim_create_user_command("JupynvimImageMode", function(o)
    local mode = o.args:match("^%s*(%S+)%s*$") or ""
    if mode == "chafa" then mode = "text" end  -- the old name of the text mode
    if mode ~= "text" and mode ~= "kitty" and mode ~= "placeholder" then
      vim.notify("Usage: :JupynvimImageMode placeholder|kitty|text", vim.log.levels.WARN)
      return
    end
    M.config.image_renderer = mode
    -- (every image goes by its own delete: nothing of what is on the screen but ours is touched)
    pcall(function() require("jupynvim.notebook.image").reset_renderer() end)
    for buf, nb in pairs(Notebook.all()) do
      nb.image_ids = {}
      Render.refresh(nb, vim.fn.bufwinid(buf))
    end
    vim.notify("jupynvim image_renderer = " .. mode, vim.log.levels.INFO)
  end, { nargs = 1, complete = function() return { "placeholder", "kitty", "text" } end })

  vim.api.nvim_create_user_command("JupynvimSaveImage", function(o)
    M.save_image(vim.api.nvim_get_current_buf(), o.args)
  end, { nargs = "?", complete = "file" })
  vim.api.nvim_create_user_command("JupynvimDeleteImage", function()
    M.delete_image(vim.api.nvim_get_current_buf())
  end, {})
  vim.api.nvim_create_user_command("JupynvimOpen", function(o) M.open(o.args) end, { nargs = 1, complete = "file" })

  -- :JupynvimOpenRemote alias:path  (alias from config.remote)
  -- :JupynvimOpenRemote user@host:/abs/path  (one-off, a session profile)
  -- Makes the alias the active session, then opens the path on that remote:
  -- a notebook as a notebook on its backend, any other file as a
  -- jupynvim:// buffer.
  vim.api.nvim_create_user_command("JupynvimOpenRemote", function(o)
    local spec, perr = M._parse_remote_spec(o.args)
    if not spec then
      vim.notify("jupynvim: " .. tostring(perr), vim.log.levels.ERROR)
      return
    end
    -- The path is the remote's: "~" and a relative path mean the remote's
    -- home, never this machine's (the backend resolves them). Judged first:
    -- a refused path (~user/name) starts no backend, adds no session
    -- profile and leaves the active remote as it was.
    local path, rerr = M._remote_path(spec.path)
    if not path then
      vim.notify("jupynvim: " .. rerr, vim.log.levels.ERROR)
      return
    end
    local alias = spec.label
    if not (M.config.remote or {})[alias] then alias = M._adhoc_profile(spec.host) end
    if path:sub(-6) == ".ipynb" then
      -- a notebook opens without waiting for its backend: the open starts it
      M._activate_remote(alias)
      M.open(path, { alias = alias })
    else
      local ok, err = pcall(M.use_remote, alias)
      if not ok then
        vim.notify("jupynvim: " .. tostring(err), vim.log.levels.ERROR)
        return
      end
      local nerr
      path, nerr = M._remote_name(alias, path)
      if nerr == "timeout" then
        vim.notify("jupynvim: " .. alias .. " did not answer (timeout)", vim.log.levels.ERROR)
        return
      end
      vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://" .. alias .. path))
    end
  end, { nargs = 1 })

  -- Point the session keys back at this machine. No backend is stopped.
  vim.api.nvim_create_user_command("JupynvimUseLocal", function() M.use_local() end, {})

  -- :JupynvimDebugFrames: dump the exact frame state so a broken render can
  -- be diagnosed without screenshots. Run it right after the breakage.
  vim.api.nvim_create_user_command("JupynvimDebugFrames", function()
    local buf = vim.api.nvim_get_current_buf()
    local nb = Notebook.get(buf)
    if not nb then print("not a jupynvim buffer"); return end
    local CellMode = require("jupynvim.notebook.cellmode")
    local win = vim.fn.bufwinid(buf)
    local info = win ~= -1 and vim.fn.getwininfo(win)[1] or {}
    local out = {}
    table.insert(out, string.format("win=%d width=%s textoff=%s win_get_width=%s wins_showing_buf=%s",
      win, tostring(info.width), tostring(info.textoff),
      tostring(win ~= -1 and vim.api.nvim_win_get_width(win)), vim.inspect(vim.fn.win_findbuf(buf))))
    -- collect header/footer extmark widths per row
    local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })
    local frames = {}
    for _, m in ipairs(marks) do
      for _, vl in ipairs(m[4].virt_lines or {}) do
        local s = ""
        for _, c in ipairs(vl) do s = s .. (c[1] or "") end
        -- a frame's top or bottom row, whatever its label says
        if s:find("╭", 1, true) or s:find("╰", 1, true) then
          table.insert(frames, string.format("  row %d  width=%d  %q", m[2], vim.fn.strwidth(s), s:sub(1, 24)))
        end
      end
    end
    table.insert(out, "frames (want width == win width " .. tostring(info.width) .. "):")
    vim.list_extend(out, frames)
    -- statuscolumn sample for the first source line of each cell
    for i, r in ipairs(CellMode.ranges(buf)) do
      local sc = CellMode._statuscol_for(buf, r.start + 1, 0):gsub("%%#%w+#", ""):gsub("%%%*", "")
      table.insert(out, string.format("  cell %d line %d statuscol=%q", i, r.start + 1, sc))
    end
    local msg = table.concat(out, "\n")
    print(msg)
    -- also stash to a register + a file so it's easy to copy
    pcall(vim.fn.setreg, "+", msg)
    pcall(function()
      local f = io.open(vim.fn.stdpath("cache") .. "/jupynvim_debug.txt", "w")
      if f then f:write(msg); f:close() end
    end)
  end, {})

  -- :JupynvimDebugHl: dump every highlight source at the cursor (treesitter,
  -- semantic tokens, syntax, jupynvim extmarks) with each group's resolved
  -- foreground. Put the cursor on a line that looks wrong (e.g. gray output)
  -- and run this; it tells us exactly which group is painting it instead of
  -- guessing from a screenshot.
  vim.api.nvim_create_user_command("JupynvimDebugHl", function()
    local buf = vim.api.nvim_get_current_buf()
    local win = vim.api.nvim_get_current_win()
    local pos = vim.api.nvim_win_get_cursor(win)
    local row, col = pos[1] - 1, pos[2]
    local function fg_of(group)
      local seen = {}
      local name = group
      while name and not seen[name] do
        seen[name] = true
        local h = vim.api.nvim_get_hl(0, { name = name })
        if h.fg then return string.format("#%06x", h.fg) end
        if h.link then name = h.link else break end
      end
      return "(no fg" .. (group ~= name and " via " .. tostring(name) or "") .. ")"
    end
    local out = {}
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    table.insert(out, string.format("row=%d col=%d text=%q", row, col, line:sub(1, 40)))
    table.insert(out, "Normal fg = " .. fg_of("Normal")
      .. " | JupynvimOutputText -> " .. fg_of("JupynvimOutputText"))
    local winhl = vim.wo[win].winhighlight
    table.insert(out, "winhighlight = " .. (winhl ~= "" and winhl or "(none)"))
    local info = vim.inspect_pos(buf, row, math.max(col, 0))
    for _, t in ipairs(info.treesitter or {}) do
      local g = "@" .. (t.capture or "?") .. "." .. (t.lang or "?")
      table.insert(out, "  treesitter " .. g .. "  fg=" .. fg_of(g) .. " (hl=" .. tostring(t.hl_group) .. ")")
    end
    for _, s in ipairs(info.semantic_tokens or {}) do
      local g = s.opts and s.opts.hl_group or "?"
      table.insert(out, "  semantic " .. tostring(g) .. "  fg=" .. fg_of(g)
        .. " prio=" .. tostring(s.opts and s.opts.priority))
    end
    for _, sy in ipairs(info.syntax or {}) do
      table.insert(out, "  syntax " .. tostring(sy.hl_group) .. "  fg=" .. fg_of(sy.hl_group))
    end
    for _, e in ipairs(info.extmarks or {}) do
      local g = e.opts and (e.opts.hl_group or e.opts.line_hl_group)
      if g then
        table.insert(out, "  extmark[" .. tostring(e.ns) .. "] " .. tostring(g)
          .. "  fg=" .. fg_of(g) .. " prio=" .. tostring(e.opts.priority))
      end
    end
    if #info.treesitter == 0 and #(info.semantic_tokens or {}) == 0 and #(info.syntax or {}) == 0 then
      table.insert(out, "  (no treesitter / semantic / syntax at this position)")
    end
    local msg = table.concat(out, "\n")
    print(msg)
    pcall(vim.fn.setreg, "+", msg)
    pcall(function()
      local f = io.open(vim.fn.stdpath("cache") .. "/jupynvim_debug.txt", "w")
      if f then f:write(msg); f:close() end
    end)
  end, {})

  -- :JupynvimExplorer: open the explorer dispatcher (remote tree if an SSH
  -- session is active, else local). Same as the explorer_keys binding.
  vim.api.nvim_create_user_command("JupynvimExplorer", function() M.explorer() end, {})

  -- :JupynvimRemoteCd <alias> <path>: re-root the remote explorer at <path>
  -- (absolute remote path, e.g. /ocean/projects/<alloc>/shared). Lets you
  -- browse/edit anywhere on the remote, not just $HOME. In the tree, `-` roots
  -- up one level and `.` prompts for a path.
  vim.api.nvim_create_user_command("JupynvimRemoteCd", function(o)
    local parts = vim.split(o.args, " ", { trimempty = true })
    local alias = parts[1] or M._active_alias
    local path = parts[2] or parts[1]
    if not alias or not path or (#parts < 2 and not M._active_alias) then
      vim.notify("usage: :JupynvimRemoteCd <alias> <path>", vim.log.levels.WARN)
      return
    end
    if #parts == 1 and M._active_alias then alias = M._active_alias; path = parts[1] end
    M._set_active_alias(alias)
    -- This is the ONLY thing that designates the working directory. Browsing
    -- the tree with `-` / backspace is navigation, not a cd, so <leader>e and
    -- <leader>E still bring you back here afterwards.
    M._note_session_cwd(alias, path)
    require("jupynvim.remote.explorer").set_root(alias, path)
  end, {
    nargs = "+",
    complete = function(_, line)
      local words = vim.split(line, " ", { trimempty = true })
      if #words <= 2 then
        local names = {}
        for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
        return names
      end
      return {}
    end,
  })

  -- :JupynvimCrossBuild: cross-compile the linux backend binary locally
  -- (static musl, runs on PSC's old glibc). Output is uploaded on the next
  -- connect of the remotes whose profile sets dev_core = true; every other
  -- remote gets the signed release of the plugin's version. One-time setup:
  -- brew install zig; cargo install cargo-zigbuild; rustup target add
  -- x86_64-unknown-linux-musl.
  -- Builds every installed linux-musl rustup target (x86_64 always once
  -- added; add aarch64-unknown-linux-musl for arm64 remotes like AWS
  -- Graviton). The upload then picks the right one per remote via uname -sm.
  -- Install or update the local backend binary: the release prebuilt
  -- (signature-checked), else a cargo build, and the in-process library with
  -- it (also when the core could not be installed). For plugin managers
  -- without a build hook, and to repair a stale binary. The download is
  -- renamed into place, so a running backend keeps its old binary until it
  -- restarts.
  vim.api.nvim_create_user_command("JupynvimInstall", function()
    -- force: try again even a prebuilt that did not run here last time
    local ok, err = pcall(require("jupynvim.backend.install").run, M._plugin_root(), { force = true })
    if M._reset_install_tried then M._reset_install_tried() end
    if not ok then
      vim.notify(tostring(err), vim.log.levels.ERROR)
      return
    end
    if M.client and M.client.job then
      -- :JupynvimReset reopens the notebooks on this same running backend;
      -- only a new backend process runs the new binary
      vim.notify("jupynvim: installed; restart Neovim to run the new backend",
        vim.log.levels.INFO)
    end
  end, { desc = "jupynvim: download or build jupynvim-core and install libjupynvim" })

  vim.api.nvim_create_user_command("JupynvimCrossBuild", function()
    local root = M._plugin_root()
    -- the deploy's dev_core notice sends a machine with no Rust toolchain
    -- here: rustup or cargo that cannot start says what to install, never
    -- an error from inside the command
    local SETUP = "install Rust (rustup), then brew install zig; cargo install cargo-zigbuild; "
      .. "rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl"
    local listed, installed = pcall(vim.fn.systemlist, { "rustup", "target", "list", "--installed" })
    if not listed then
      vim.notify("jupynvim: :JupynvimCrossBuild needs rustup, which is not on PATH; one-time setup: " .. SETUP,
        vim.log.levels.WARN)
      return
    end
    installed = installed or {}
    local targets = {}
    for _, t in ipairs(installed) do
      if t:match("linux%-musl$") then table.insert(targets, t) end
    end
    if #targets == 0 then
      vim.notify("jupynvim: no linux-musl rustup targets installed.\n" ..
                 "  rustup target add x86_64-unknown-linux-musl" ..
                 "  (and aarch64-unknown-linux-musl for arm64 remotes)", vim.log.levels.WARN)
      return
    end
    local function build(i)
      if i > #targets then return end
      local triple = targets[i]
      vim.notify("jupynvim: cross-building " .. triple .. " ...", vim.log.levels.INFO)
      -- the backend's package only, as the cross build before an upload does
      local cmd = M._cross_build_cmd(triple)
      local started, serr = pcall(vim.system, cmd, { text = true }, function(res)
        vim.schedule(function()
          if res.code == 0 then
            M._binary_verified = {}  -- force re-upload check on next connect
            -- one line that fits the message line (native.lua _one_line);
            -- where the build is goes to the log
            local line = ("jupynvim: %s built; uploaded on the next connect of profiles with dev_core = true")
              :format(triple)
            pcall(function()
              require("jupynvim.log").info(line .. ": " .. root .. "/core/target/" .. triple .. "/release/jupynvim-core")
            end)
            local okf, fit = pcall(function()
              return require("jupynvim.native")._one_line(line, ("jupynvim: %s built, for dev_core = true"):format(triple))
            end)
            vim.notify(okf and fit or line, vim.log.levels.INFO)
          else
            vim.notify("jupynvim: " .. triple .. " build failed:\n" ..
              (res.stderr or res.stdout or "?"), vim.log.levels.ERROR)
          end
          build(i + 1)
        end)
      end)
      if not started then
        vim.notify(("jupynvim: %s build could not start %s (%s); one-time setup: %s"):format(triple,
          tostring(cmd[1]), vim.trim(tostring(serr)), SETUP), vim.log.levels.ERROR)
      end
    end
    build(1)
  end, {})

  -- :JupynvimUseJob <alias> [<jobid>]: route next backend spawn through
  -- srun --jobid=N --overlap. Omit jobid to clear (back to login node).
  vim.api.nvim_create_user_command("JupynvimUseJob", function(o)
    local parts = vim.split(o.args, " ", { trimempty = true })
    if #parts == 0 then
      vim.notify("usage: :JupynvimUseJob <alias> [<jobid>]", vim.log.levels.WARN)
      return
    end
    -- every word after the alias is the job id: a third word, or a hint typed
    -- as written (`<new jobid>`), is a usage error in M.use_job
    M.use_job(parts[1], table.concat(parts, " ", 2))
  end, {
    nargs = "+",
    complete = function(_, line)
      local words = vim.split(line, " ", { trimempty = true })
      if #words <= 2 then
        local names = {}
        for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
        return names
      end
      return {}
    end,
  })

  -- :JupynvimConnect <alias>: open a terminal split for interactive SSH
  -- auth (password / 2FA). Sets up a ControlMaster socket; future
  -- :JupynvimOpenRemote calls for this alias reuse it without prompting.
  -- :JupynvimConnect                 -> pick a profile (or "new connection")
  -- :JupynvimConnect <alias>         -> connect a configured profile
  -- :JupynvimConnect <user@host>     -> ad-hoc connection (session profile;
  --                                     add to config.remote to persist)
  vim.api.nvim_create_user_command("JupynvimConnect", function(o)
    local arg = vim.trim(o.args or "")
    if arg == "" then return M.connect_choose() end
    if (M.config.remote or {})[arg] then return M.connect(arg) end
    -- ssh-config aliases (e.g. a gcloud/EC2 Host entry) have no @ or dot;
    -- accept them when they exist in ~/.ssh/config.
    if vim.tbl_contains(M._ssh_config_hosts(), arg)
       or arg:find("@") or arg:find("%.") then
      return M.connect_adhoc(arg)
    end
    -- one line (connect.lua notice()): a connect never stops at a hit-enter prompt
    M._notice(vim.log.levels.WARN, "jupynvim: no profile or ssh-config host '" .. arg ..
      "'; use user@host for a new one", "jupynvim: no profile '" .. arg .. "'")
  end, {
    nargs = "?",
    complete = function()
      -- Same filtered/deduped list as the chooser: one name per real machine.
      local names = {}
      for _, t in ipairs(M._connect_targets()) do table.insert(names, t.name) end
      return names
    end,
  })

  -- :JupynvimLspStatus: dump the remote-LSP attach chain breadcrumbs
  -- (resolved servers, probe/install results, root, server/client state).
  vim.api.nvim_create_user_command("JupynvimLspStatus", function()
    require("jupynvim.remote.lsp").status()
  end, {})

  -- :JupynvimRpcStats: print per-method RPC counts since the last reset, then
  -- reset. Run once to clear, do the laggy action (e.g. j/k around a big cell),
  -- run again: the counts are exactly what crossed the link during that window.
  vim.api.nvim_create_user_command("JupynvimRpcStats", function()
    local rpc = require("jupynvim.rpc")
    local function fmt(label, t)
      local rows = {}
      for k, v in pairs(t) do rows[#rows + 1] = { k, v } end
      table.sort(rows, function(a, b) return a[2] > b[2] end)
      local lines = { label .. ":" }
      if #rows == 0 then lines[#lines + 1] = "    (none)" end
      for _, r in ipairs(rows) do lines[#lines + 1] = string.format("    %5d  %s", r[2], r[1]) end
      return table.concat(lines, "\n")
    end
    local out = fmt("outgoing (nvim -> backend)", rpc.stats.out)
    local inc = fmt("incoming (backend -> nvim)", rpc.stats.inc)
    rpc.reset_stats()
    vim.notify("jupynvim RPC since last reset (now reset):\n" .. out .. "\n" .. inc, vim.log.levels.INFO)
  end, {})

  -- :JupynvimRenderStats: local-render counters (frame re-renders, tty/kitty
  -- writes and their byte volume) since last reset, then reset. Pairs with
  -- JupynvimRpcStats: if RPC is zero but these are high during the laggy
  -- action, the cost is local rendering, not the link.
  vim.api.nvim_create_user_command("JupynvimRenderStats", function()
    local img = require("jupynvim.notebook.image")
    local rnd = require("jupynvim.notebook.render")
    local st = img.stats()
    local msg = string.format(
      "jupynvim render since last reset (now reset):\n    renders:   %d\n    tty writes: %d  (%d KB)"
        .. "\n      through nvim_ui_send: %d  (%d KB)"
        .. "\n    gif frames: %d sent, %d skipped out of view or while no terminal showed the editor, %d skipped waiting for the terminal, %d waited for a quiet screen"
        .. "\n      terminal answers: %d of %d asked, %d given up"
        .. "\n      markers: %d of %d answered, %d given up"
        .. "\n    placement re-asserts: %d"
        .. "\n    held while no terminal showed the editor: %d writes (%d KB), %d images sent again"
        .. "\n    images: %d uploaded (%d KB to the terminal), %d in the terminal (%d MB of a budget of %d MB, limit %d MB), %d evicted"
        .. "\n      medium: %s, cell: %dx%d px (%s), scale: %s, scheme: %s"
        .. "\n      graphics: %s, terminal: %s, why: %s",
      rnd._render_n or 0, img._tty_n or 0, math.floor((img._tty_bytes or 0) / 1024),
      img._ui_send_n or 0, math.floor((img._ui_send_bytes or 0) / 1024),
      img._frames_sent or 0, img._frames_skipped or 0, img._frames_held or 0, img._frames_quiet or 0,
      img._acks_got or 0, img._acks_sent or 0, img._ack_timeouts or 0,
      img._marks_got or 0, img._marks_sent or 0, img._marks_lost or 0,
      img._place_writes or 0,
      img._held_n or 0, math.floor((img._held_bytes or 0) / 1024), img._resent_n or 0,
      st.uploads, math.floor(st.terminal_bytes / 1024), st.images, math.floor(st.storage / 1048576),
      math.floor(st.budget / 1048576), math.floor(st.storage_limit / 1048576), st.evictions,
      tostring(st.medium), st.cell_w, st.cell_h, st.cell_exact and "exact" or "estimated",
      tostring(st.scale), st.scheme,
      st.graphics == nil and "asking" or (st.graphics and "yes" or "no (text mode)"), tostring(st.identity), tostring(st.why))
    if type(st.tmux) == "table" and st.tmux.known then
      msg = msg .. string.format("\n      tmux: allow-passthrough %s, pane %s, %d client(s), hooks %s",
        st.tmux.passthrough == "" and "(no such option)" or st.tmux.passthrough, st.tmux.hidden and "hidden" or "shown",
        st.tmux.clients, tostring(st.tmux.hooks_state or "not set"))
    end
    rnd._render_n = 0
    -- what is still on its way counts in the next period (image.lua)
    img.reset_stats()
    img.reset_image_stats()
    vim.notify(msg, vim.log.levels.INFO)
  end, {})

  -- :JupynvimPauseAnimations: toggle all gif animation timers. A/B test for
  -- whether animation drives navigation lag over a remote backend, and a
  -- workaround if it does.
  vim.api.nvim_create_user_command("JupynvimPauseAnimations", function()
    local img = require("jupynvim.notebook.image")
    if img.animations_paused() then
      img.resume_animations()
      vim.notify("jupynvim: animations resumed", vim.log.levels.INFO)
    else
      img.pause_animations()
      vim.notify("jupynvim: animations paused", vim.log.levels.INFO)
    end
  end, {})

  -- :JupynvimPalette: the color tokens everything jupynvim draws with, taken
  -- from the colorscheme, and where each one came from.
  vim.api.nvim_create_user_command("JupynvimPalette", function()
    require("jupynvim.palette").show()
  end, { desc = "Show the palette tokens and where each came from" })

  -- :JupynvimLspRetry [alias]: clear cached LSP provisioning failures and
  -- re-attach remote language servers for open jupynvim:// buffers.
  vim.api.nvim_create_user_command("JupynvimLspRetry", function(o)
    local alias = vim.trim(o.args or "")
    require("jupynvim.remote.lsp").retry(alias ~= "" and alias or M._active_alias)
  end, {
    nargs = "?",
    complete = function()
      local names = {}
      for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
      return names
    end,
  })

  -- :JupynvimDisconnect <alias>: close the ControlMaster socket. Completes
  -- with the same target list as Connect (profiles + ssh-config hosts), with
  -- live-socket targets first.
  vim.api.nvim_create_user_command("JupynvimDisconnect", function(o) M.disconnect(o.args) end, {
    nargs = 1,
    complete = function()
      local names = {}
      for _, t in ipairs(M._connect_targets()) do table.insert(names, t.name) end
      return names
    end,
  })

  -- On nvim exit we only stop the backend SUBPROCESSES (clean shutdown of
  -- jupynvim-core over each transport), but DELIBERATELY LEAVE the SSH
  -- ControlMaster sockets alive. ControlPersist keeps them for their TTL
  -- (4h), so the next nvim session reuses them WITHOUT re-auth, which is critical
  -- with password+2FA logins where re-auth every restart is painful.
  -- Use :JupynvimDisconnect <alias> for explicit teardown.
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- First: nothing is recovered from here on, the backend is stopped on
      -- purpose (the exits that follow are not crashes).
      M._leaving = true
      for b, nb in pairs(Notebook.all()) do
        pcall(M._persist_cursor_positions, nb, b)
      end
      for _, client in pairs(M.clients or {}) do
        pcall(function() client:stop() end)
      end
    end,
  })
  vim.api.nvim_create_user_command("JupynvimRunCell", function() M.run_cell(0, { advance = false }) end, {})
  vim.api.nvim_create_user_command("JupynvimRunAll", function() M.run_all(0) end, {})
  vim.api.nvim_create_user_command("JupynvimKernel", function() M.kernel_picker(0) end, {})
  vim.api.nvim_create_user_command("JupynvimRestart", function() M.restart_kernel(0) end, {})
  vim.api.nvim_create_user_command("JupynvimClearOutputs", function() M.clear_outputs(0) end, {})
  vim.api.nvim_create_user_command("JupynvimClearCellOutput", function() M.clear_cell_output(0) end, {})

  -- Starts the backend again for notebooks that lost it and restores them from
  -- the editor's copy (unsaved edits and outputs stay). :JupynvimReset reloads
  -- from disk instead.
  vim.api.nvim_create_user_command("JupynvimRecover", function() M.recover() end, {
    desc = "jupynvim: restart the backend for notebooks that lost it and reattach them",
  })

  -- Nuclear reset: close all sessions, wipe all notebook buffers, reload from
  -- disk. Each notebook is closed on, and reopened from, its own backend.
  vim.api.nvim_create_user_command("JupynvimReset", function()
    -- The reopen below must meet a backend that starts, not the stub of a guard
    -- trip: forget the crash history and every stub first.
    M._crash_log = {}
    M._blocked = {}
    M._lifted_stubs = {}
    for alias, cl in pairs(M.clients or {}) do
      if cl.blocked then M.clients[alias] = nil end
    end
    if M.client and M.client.blocked then M.client = nil end
    for buf, nb in pairs(Notebook.all()) do
      -- reopened by the path its backend opened: the buffer name is resolved
      -- against this machine (through symlinks), which can name nothing on a
      -- remote
      local alias, path = nb.alias, nb.path
      local cl = nb.session_id and M._live_client(nb)
      if cl then cl:call("close", { session_id = nb.session_id }, function() end) end
      Notebook.remove(buf)
      pcall(Image.clear_all)
      if vim.api.nvim_buf_is_valid(buf) then
        -- a notebook closed with :bdelete stays closed; one that 'nohidden'
        -- unloaded is still on the buffer list and comes back
        local closed = not vim.api.nvim_buf_is_loaded(buf) and vim.fn.buflisted(buf) == 0
        vim.api.nvim_buf_delete(buf, { force = true })
        if not closed and path:match("%.ipynb$") then
          vim.defer_fn(function() M.open(path, { force = true, alias = alias }) end, 100)
        end
      end
    end
    vim.notify("jupynvim: reset complete", vim.log.levels.INFO)
  end, {})

  -- What a failed write needs to stop the rest of a typed line (M._bufwrite
  -- in init.lua): the line that is running, and, for a write-all, the buffer
  -- it stops at. Both end when the next line is typed and when the loop is
  -- idle. The write after the last buffer of a write-all is a plain file's
  -- or one that a BufWriteCmd takes; a plain file's BufWritePost stops it.
  -- Whether a key was read since the loop was last idle tells a write that a
  -- typed line or key drives from one a vim.defer_fn callback makes
  -- (M._unattended_write); the listener sets a flag, and after a failed write
  -- in Insert, Replace or Command-line mode (M._drop_rest) it drops the keys
  -- no one typed, the rest of the mapping, up to the key the write put after
  -- them (M._DROP_END), a typed key or the loop being idle.
  local chain = vim.api.nvim_create_augroup("jupynvim_write_chain", { clear = true })
  vim.api.nvim_create_autocmd("CmdlineLeave", {
    group = chain,
    callback = function()
      M._chain_clear()
      local ev = vim.v.event
      if ev.cmdtype == ":" and not ev.abort then M._cmdline_now = vim.fn.getcmdline() end
    end,
  })
  vim.api.nvim_create_autocmd("SafeState", { group = chain, callback = function() M._chain_idle() end })
  vim.on_key(function(key, typed)
    M._key_seen = true
    if M._drop_rest then
      -- the end of the keys the failed write found (M._DROP_END), a typed key,
      -- or no key left behind this one (the <Esc> :normal makes when its
      -- keys run out, if the end was flushed): the drop is over
      if key == M._DROP_END or typed ~= "" or vim.fn.state("m") == "" then
        M._drop_rest = nil
        if key == M._DROP_END then return "" end
        return
      end
      return ""
    end
  end, vim.api.nvim_create_namespace("jupynvim_write_chain"))
  -- (A notebook or a jupynvim:// file fires BufWritePost itself, inside its write (M._bufwrite), which
  -- interrupts when it ends: the event of that write interrupts nothing.)
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = chain,
    command = "if get(g:, 'jupynvim_interrupt_at', 0) == expand('<abuf>') + 0 && !v:lua.require'jupynvim'._firing_save_events(expand('<abuf>') + 0) | let g:jupynvim_interrupt_at = 0 | call interrupt() | endif",
  })

  -- Diagnostic: print the current state of the notebook buffer.
  vim.api.nvim_create_user_command("JupynvimDebug", function()
    local buf = vim.api.nvim_get_current_buf()
    local nb = Notebook.get(buf)
    if not nb then
      print("no notebook for buffer " .. buf)
      return
    end
    print(string.format("buf=%d session=%s path=%s", buf, nb.session_id:sub(1,8), nb.path))
    print("backend: " .. (nb.alias or "local"))
    print(string.format("buffer line count: %d", vim.api.nvim_buf_line_count(buf)))
    print(string.format("nb.cells count:    %d", #nb.cells))
    -- Window dup detection: if more than one window shows this buffer, the user
    -- is seeing apparent "duplicate cells" because both windows render the same buffer.
    local wins = vim.fn.win_findbuf(buf)
    print(string.format("windows showing this buf: %d  (Ctrl-w o to close others)", #wins))
    for i, c in ipairs(nb.cells) do
      print(string.format("  [%d] id=%s type=%s ec=%s outs=%d", i, c.id, c.cell_type, tostring(c.execution_count), #(c.outputs or {})))
    end
    print(string.format("image.supported: %s", tostring(Image.supported())))
    print(string.format("image_ids: %s", vim.inspect(nb.image_ids or {})))
    print(string.format("images: %s", vim.inspect(Image.stats())))
  end, {})
end

return Commands
