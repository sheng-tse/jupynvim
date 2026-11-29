-- The kernel's environment for the language servers of a notebook.
--
-- A server attached to a local notebook resolves names against the notebook
-- kernel's environment, at start and after the kernel changes (Python gets the
-- interpreter, Julia the project, R the libraries):
--
--   Python  EV.python_settings(name, py, extra): the interpreter and its
--           site-packages in the keys each server reads (pyright and
--           basedpyright, pylsp, ty; ruff reads none). EV.python_change sends
--           them to the running servers when the kernel's interpreter changes.
--           The interpreter is the one the open's kernel start names
--           (init.lua M._after_paint) and, after that, the one the reply of a
--           start or a restart names (init.lua sync_kernel_python); its
--           site-packages come from backend/probes.lua, asked without blocking
--           and remembered. EV.on_kernel is for Julia and R.
--   Julia   the kernel's project is the server's first script argument (what
--           LanguageServer.jl's choose_env() reads), its workspace folders hold
--           the project and every `path` dependency of its manifest, and
--           JULIA_LOAD_PATH is the kernelspec's, so the server's own packages
--           still load. A kernel on another project restarts the server with it.
--   R       R_LIBS is what the server's own R reports as .libPaths() (under the
--           config's own cmd_env, in the server's root), then the kernel's
--           libraries that are not among them, and only when the kernel runs
--           the same R (same R.home(), major.minor and platform): packages built
--           for one R do not load into another. The server keeps loading
--           languageserver and its dependencies from its own libraries. Another
--           R hands nothing over (one INFO line). The server's R is the config's
--           cmd[1] when that is an R or an Rscript, else the first R on the
--           launch PATH (Mason's r-languageserver wrapper). A kernel on another
--           R or with other libraries restarts the server; one that gives the
--           same R_LIBS does not.
--
-- What the kernel's environment is comes from its kernelspec, asked of the
-- notebook's own backend (list_kernels) and then of the kernel's own Julia or R
-- (EV.probe: `julia ... -e` or `R -e` in the notebook's folder with the
-- kernelspec's env), and an R server's own R is asked the same way (EV.server_r:
-- the config's R or Rscript, or PATH's R, with the config's cmd_env in the
-- server's root). It never blocks: the question is a call whose answer
-- runs a callback, the probe is vim.system with a callback, and an answer is
-- kept for EV.ttl_ms by (binary, flags, env, cwd). A probe that fails, or runs
-- past its limit (EV.timeout(): setup's lsp_env_timeout_ms, 10 s by default),
-- starts the server without the injection and logs one warn line. A remote
-- notebook has no injection: its kernel's files are on the remote.
--
-- No `julia/*` notification is ever sent to a server (LanguageServer.jl 6.x
-- stops on one it does not know), so a change of project is a restart.

local Log = require("jupynvim.log")

local EV = {}

-- A probe that takes longer than its limit is stopped and counts as failed. The
-- limit is setup({ lsp_env_timeout_ms = N }), a whole number of milliseconds of
-- at least 1 (a fraction is dropped), read when each probe starts. Any other
-- value is refused as the plugin's other number options are: the default stays,
-- and the plugin's log and :checkhealth jupynvim say why (EV.timeout_problem).
EV.DEFAULT_TIMEOUT_MS = 10000
-- (a spec sets this to stand in for the setting; nil reads the setting)
EV.timeout_ms = nil
-- How long an answer is kept. A kernel restarted a minute after Project.toml or
-- the manifest changed asks again; the open's probe and the start of the kernel
-- right after it share one.
EV.ttl_ms = 30000

local uv = vim.uv

-- The setting as setup() left it, and why it is refused (nil when it is not).
local function timeout_setting()
  local J = package.loaded["jupynvim"]
  local v
  if type(J) == "table" and type(J.config) == "table" then v = J.config.lsp_env_timeout_ms end
  if v == nil then return nil end
  local n = tonumber(v)
  if not n or n ~= n or n < 1 or n == math.huge then
    return nil, ("lsp_env_timeout_ms = %s is not a positive number of milliseconds; the default, %d, is used")
      :format(vim.inspect(v), EV.DEFAULT_TIMEOUT_MS)
  end
  return math.floor(n)
end

-- Why setup's lsp_env_timeout_ms is refused, or nil.
function EV.timeout_problem()
  local _, why = timeout_setting()
  return why
end

-- The limit of the probe that starts now, in milliseconds. A refused setting is
-- logged once for each value it is given.
local warned_for
function EV.timeout()
  if EV.timeout_ms ~= nil then return EV.timeout_ms end
  local ms, why = timeout_setting()
  if why then
    if warned_for ~= why then
      warned_for = why
      Log.warn("lsp env: " .. why)
    end
    return EV.DEFAULT_TIMEOUT_MS
  end
  return ms or EV.DEFAULT_TIMEOUT_MS
end

local function now_ms() return uv.hrtime() / 1e6 end
local function basename(p) return type(p) == "string" and p:match("[^/]*$") or "" end

-- ---------- which servers are which ----------

-- Python servers by the name nvim-lspconfig gives them; the settings each reads
-- differ, the rest are told what pyright is.
local PY_KIND = { pyright = "pyright", basedpyright = "pyright", pylsp = "pylsp", ty = "ty", ruff = "ruff" }

local function holds(list, ft)
  if type(list) ~= "table" then return false end
  for _, v in ipairs(list) do if v == ft then return true end end
  return false
end

-- "pyright" (the family), "pylsp", "ty", "ruff", "other" (a Python server this
-- does not know: its config holds python), or nil.
function EV.python_kind(name, filetypes)
  local k = PY_KIND[name]
  if k then return k end
  if holds(filetypes, "python") then return "other" end
  return nil
end

-- "julia" or "r" for a server of that language: by its name, else because its
-- config names the notebook's filetype. A config with no filetypes is no
-- language's server.
function EV.env_language(name, ft, filetypes)
  if name == "julials" then return "julia" end
  if name == "r_language_server" then return "r" end
  if (ft == "julia" or ft == "r") and holds(filetypes, ft) then return ft end
  return nil
end

-- ---------- Python ----------

-- { settings = ..., init_options = ... } for `name`, or nil for a server that
-- reads none (ruff). `extra` is the interpreter's site-packages directories.
-- ty reads the settings of its own configuration file (`environment.python`,
-- `environment.extra-paths`) under `ty.configuration`.
function EV.python_settings(name, py, extra)
  if type(py) ~= "string" or py == "" then return nil end
  extra = extra or {}
  local kind = EV.python_kind(name) or "other"
  if kind == "ruff" then return nil end
  if kind == "pylsp" then
    return { settings = { pylsp = { plugins = { jedi = { environment = py, extra_paths = extra } } } } }
  end
  if kind == "ty" then
    return {
      settings = { ty = { configuration = { environment = { python = py, ["extra-paths"] = extra } } } },
      init_options = { configuration = { environment = { python = py, ["extra-paths"] = extra } } },
    }
  end
  -- pyright, basedpyright and a server this does not know. pythonPath alone is
  -- not enough for basedpyright: it probes <pythonPath>/../lib for
  -- site-packages instead of running the interpreter, and Homebrew Python's
  -- site-packages live elsewhere.
  return {
    settings = {
      python = { pythonPath = py, analysis = { extraPaths = extra } },
      basedpyright = { python = { pythonPath = py }, analysis = { extraPaths = extra } },
    },
    init_options = {
      settings = { python = { pythonPath = py }, basedpyright = { analysis = { extraPaths = extra } } },
    },
  }
end

-- What a Python server was given of the kernel, compared to tell a change.
function EV.python_signature(py, extra)
  return py .. "\0" .. table.concat(extra or {}, "\0")
end

-- Python servers attached to `buf` learn the kernel's interpreter. pyright and
-- basedpyright are sent settings = null, which per the LSP spec tells the server
-- to fetch them again (workspace/configuration, answered from client.settings,
-- which is set here; inline settings do not always make basedpyright refresh
-- its module resolution, which is why lspconfig's own
-- :LspPyrightSetPythonPath does the same). The others take the settings
-- inline. ruff reads none. A client that holds these already is not told again.
-- A client that is still starting (not initialized: its server has not answered
-- initialize) is told nothing: it gets the settings, and Neovim sends them with
-- the workspace/didChangeConfiguration it makes at its initialization, which is
-- also what the server's own workspace/configuration is answered from.
function EV.python_change(buf, py, extra)
  if type(py) ~= "string" or py == "" then return end
  extra = extra or {}
  local sig = EV.python_signature(py, extra)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf, _uninitialized = true })) do
    local cfg = client.config or {}
    local kind = EV.python_kind(client.name, cfg.filetypes)
    if kind and kind ~= "ruff" and (kind ~= "other" or cfg._jnv_py ~= nil) then
      local seen = client._jnv_py or cfg._jnv_py
      if seen ~= sig then
        local s = EV.python_settings(client.name, py, extra)
        client.settings = vim.tbl_deep_extend("force", client.settings or {}, s.settings)
        client._jnv_py = sig
        if client.initialized then
          local payload = (kind == "pyright" or kind == "other") and { settings = vim.NIL } or { settings = client.settings }
          pcall(client.notify, client, "workspace/didChangeConfiguration", payload)
        end
      end
    end
  end
end

-- ---------- the probe ----------

local cache = {}

-- Forget every answer (a spec starts from nothing).
function EV._reset() cache = {} end

-- The default environment (@v1.12, what a kernel with no project runs in) is no
-- project of the kernel's: the server falls back to it by itself, and a notebook
-- would get its folder as a workspace folder for nothing.
local JULIA_SCRIPT = [[
let p = Base.active_project()
    if p !== nothing && p == Base.load_path_expand("@v#.#")
        p = nothing
    end
    pd = p === nothing ? "" : dirname(p)
    lp = join(Base.load_path(), "\x1f")
    deps = String[]
    if p !== nothing
        try
            m = Base.project_file_manifest_path(p)
            if m === nothing
                for n in ("Manifest-v$(VERSION.major).$(VERSION.minor).toml", "JuliaManifest.toml", "Manifest.toml")
                    c = joinpath(dirname(p), n)
                    if isfile(c)
                        m = c
                        break
                    end
                end
            end
            if m !== nothing
                t = Base.parsed_toml(m)
                d = haskey(t, "manifest_format") ? get(t, "deps", Dict{String,Any}()) : t
                for (_, v) in d, e in (v isa AbstractVector ? v : [v])
                    if e isa AbstractDict && haskey(e, "path")
                        push!(deps, normpath(joinpath(dirname(m), e["path"])))
                    end
                end
            end
        catch
        end
    end
    print(pd, "\0", lp, "\0", join(deps, "\x1f"))
end
]]

-- The line before the answer: a startup file of the project (renv's) may print
-- too, and what it prints is no library. The answer is R.home(), the R's version
-- and platform ("4 5.1 x86_64-apple-darwin20": the same R is the same home,
-- version and platform), then .libPaths(), one per line.
local R_MARK = "@@jnv-libpaths@@"
local R_SCRIPT = ('cat("%s", R.home(), paste(R.version$major, R.version$minor, R.version$platform), .libPaths(), sep = "\\n")')
  :format(R_MARK)

local function split_plain(s, sep)
  local out, from = {}, 1
  while true do
    local a, b = s:find(sep, from, true)
    if not a then
      out[#out + 1] = s:sub(from)
      return out
    end
    out[#out + 1] = s:sub(from, a - 1)
    from = b + 1
  end
end

local function nonempty(list)
  local out = {}
  for _, v in ipairs(list) do if v ~= "" then out[#out + 1] = v end end
  return out
end

-- The kernelspec's own tool and the flags that say which environment it runs:
-- Julia's --project flags, R's none. Julia: argv[1] when it is a julia, else
-- julia. R: argv[1] when it is R or Rscript, else R.
local function command_of(lang, spec)
  local argv = type(spec.argv) == "table" and spec.argv or {}
  local first = argv[1]
  if lang == "julia" then
    local bin = (type(first) == "string" and basename(first):find("^julia")) and first or "julia"
    local flags = {}
    for i = 2, #argv do
      local a = argv[i]
      if type(a) == "string" and (a == "--project" or a:find("^%-%-project=")) then flags[#flags + 1] = a end
    end
    return bin, flags
  end
  local b = type(first) == "string" and basename(first) or ""
  local bin = (b == "R" or b == "Rscript") and first or "R"
  return bin, {}
end

local function env_of(spec)
  local env = {}
  if type(spec.env) == "table" then
    for k, v in pairs(spec.env) do
      if type(k) == "string" and type(v) == "string" then env[k] = v end
    end
  end
  return env
end

local function key_of(bin, flags, env, cwd)
  local pairs_ = {}
  for k, v in pairs(env) do pairs_[#pairs_ + 1] = k .. "=" .. v end
  table.sort(pairs_)
  return vim.json.encode({ bin, flags, pairs_, cwd })
end

local function parse_julia(out, env)
  local f = split_plain(out, "\0")
  if #f ~= 3 then return nil, "unexpected answer: " .. vim.inspect(out:sub(1, 120)) end
  -- the manifest's order is a dictionary's: sorted, so the folders of a server and a
  -- restart's comparison do not depend on it
  local deps = nonempty(split_plain(f[3], "\31"))
  table.sort(deps)
  return {
    kind = "julia",
    project = f[1],
    load_path = nonempty(split_plain(f[2], "\31")),
    deps = deps,
    env = env,
  }
end

local function parse_r(out, env)
  local rows, seen = {}, false
  for line in out:gmatch("[^\n]+") do
    line = line:gsub("\r$", "")
    if seen then
      if line ~= "" then rows[#rows + 1] = line end
    elseif line == R_MARK then
      seen = true
    end
  end
  if not seen or #rows < 2 then return nil, "no libraries in the answer: " .. vim.inspect(out:sub(1, 120)) end
  -- two spellings of one home (a symlinked R_HOME) are the same R
  local home = uv.fs_realpath(rows[1]) or rows[1]
  return { kind = "r", home = home, ver = rows[2], paths = vim.list_slice(rows, 3), env = env }
end

-- The probes that run, by their cache key: a process vim.system started is not
-- stopped when Neovim exits (one jobstart started is), and would go on past
-- its limit, which only this Neovim enforced (a cold Julia for many seconds, a
-- hung one for good). A Neovim that exits while probes run stops them with SIGKILL,
-- as native.lua does its own probe. The autocmd is made with the first probe.
local running = {}
local leave_hooked = false
local function hook_leave()
  if leave_hooked then return end
  leave_hooked = true
  pcall(vim.api.nvim_create_autocmd, "VimLeavePre", {
    group = vim.api.nvim_create_augroup("jupynvim_lsp_env_leave", { clear = true }),
    callback = function()
      for _, proc in pairs(running) do pcall(proc.kill, proc, "sigkill") end
    end,
  })
end

-- Runs one probe, `cmd` in `cwd` with `env`, and calls done(result, err) once, on the
-- main loop. `key` is what the answer is kept by (for EV.ttl_ms, failures too: a
-- probe that failed is not asked again within it), a run in flight is joined,
-- `parse(stdout, env)` reads the answer and `failed(err)` is the warn line of a
-- probe that has none.
local function run_cached(key, cmd, cwd, env, parse, failed, done)
  local entry = cache[key]
  if entry then
    if entry.waiting then
      table.insert(entry.waiting, done)
      return
    end
    if now_ms() - entry.at < EV.ttl_ms then
      vim.schedule(function() done(entry.result, entry.err) end)
      return
    end
  end
  entry = { waiting = { done } }
  cache[key] = entry
  local function finish(result, err)
    local waiting = entry.waiting
    entry.waiting, entry.result, entry.err, entry.at = nil, result, err, now_ms()
    if err then Log.warn(failed(err)) end
    for _, cb in ipairs(waiting) do
      local ok, e = pcall(cb, result, err)
      if not ok then Log.error("lsp env: a probe callback failed: " .. tostring(e)) end
    end
  end
  -- (the exit callback runs on a later turn of the loop, after `box.proc` is set)
  local box = {}
  local limit = EV.timeout()
  local ok, err = pcall(vim.system, cmd, { cwd = cwd, env = env, text = true, timeout = limit },
    function(res)
      vim.schedule(function()
        if box.proc then running[box.proc] = nil end
        if res.signal ~= 0 or res.code ~= 0 then
          local why = res.code == 124 and ("no answer in %d ms"):format(limit)
            or ("exit %s: %s"):format(tostring(res.code), vim.trim((res.stderr or ""):match("[^\n]*") or ""))
          return finish(nil, why)
        end
        finish(parse(res.stdout or "", env))
      end)
    end)
  if not ok then
    -- the tool is not there, or the folder is not
    vim.schedule(function() finish(nil, tostring(err)) end)
    return
  end
  box.proc = err
  running[err] = err
  hook_leave()
end

-- Runs the probe of one kernelspec and calls done(result, err) once, on the main loop.
local function run_probe(lang, spec, cwd, done)
  local bin, flags = command_of(lang, spec)
  local env = env_of(spec)
  local cmd
  if lang == "julia" then
    cmd = { bin, "--startup-file=no", "--history-file=no" }
    vim.list_extend(cmd, flags)
    vim.list_extend(cmd, { "-e", JULIA_SCRIPT })
  else
    cmd = { bin, "--no-echo", "--no-restore", "-e", R_SCRIPT }
  end
  run_cached(key_of(bin, flags, env, cwd), cmd, cwd, env, lang == "julia" and parse_julia or parse_r, function(err)
    return ("lsp env: the %s probe of kernelspec %s failed (%s); its language servers start without the kernel's environment")
      :format(lang, tostring(spec.name), err)
  end, done)
end

-- EV.server_r(cfg, root, cb): cb(result, err) later, on the main loop, with the
-- R that runs the language server of `cfg`, as EV.probe gives a kernel's:
--   { kind = "r", home, ver, paths = { ... .libPaths() ... }, env = <the config's cmd_env> }
-- or (nil, err). That R is cmd[1] when it is an R or an Rscript, bare or
-- absolute (nvim-lspconfig's default); else the first R on the launch PATH,
-- which is what a wrapper that execs R finds (Mason's r-languageserver). It runs
-- with the config's own cmd_env as the user wrote it (never the kernel's
-- libraries, never what this module adds) in the folder the server runs in, so
-- its .libPaths() is the one the server's own command would have. A bare name
-- is left to vim.system, which resolves it on the PATH of that environment as
-- the server's own start does.
function EV.server_r(cfg, root, cb)
  local cmd = type(cfg.cmd) == "table" and cfg.cmd or {}
  local first = type(cmd[1]) == "string" and cmd[1] or ""
  local b = basename(first)
  local bin, argv = "R", { "--no-echo", "--no-restore", "-e", R_SCRIPT }
  if b == "Rscript" then
    bin, argv = first, { "-e", R_SCRIPT }
  elseif b == "R" then
    bin = first
  end
  local env = env_of({ env = cfg.cmd_env })
  local cwd = type(cfg.cmd_cwd) == "string" and cfg.cmd_cwd ~= "" and cfg.cmd_cwd or root
  if type(cwd) ~= "string" or cwd == "" or vim.fn.isdirectory(cwd) ~= 1 then cwd = nil end
  local full = { bin }
  vim.list_extend(full, argv)
  run_cached(key_of(bin, { "language-server" }, env, cwd), full, cwd, env, parse_r, function(err)
    return ("lsp env: the probe of the R language server's R (%s) failed (%s); it starts without the kernel's libraries")
      :format(bin, err)
  end, cb)
end

-- The kernelspec a notebook's kernel runs: the started kernel's name, else the
-- notebook's own, the way the backend resolves it (the name, then a name that
-- starts with it and a dash, then the first of the language).
local function find_spec(specs, name, language)
  if type(specs) ~= "table" then return nil end
  if type(name) == "string" and name ~= "" then
    for _, s in ipairs(specs) do if s.name == name then return s end end
    for _, s in ipairs(specs) do
      if type(s.name) == "string" and s.name:sub(1, #name + 1) == name .. "-" then return s end
    end
  end
  for _, s in ipairs(specs) do
    if type(s.language) == "string" and s.language:lower() == language then return s end
  end
  return nil
end

-- The name of the kernelspec a notebook's kernel runs, or nil: the started
-- kernel's, else the notebook's own.
local function kernel_name_of(nb)
  if nb._jnv_kernel_name then return nb._jnv_kernel_name end
  local ks = type(nb.metadata) == "table" and nb.metadata.kernelspec
  return type(ks) == "table" and ks.name or nil
end

-- EV.probe(nb, lang, cb): cb(result, err) later, on the main loop, with
--   Julia  { kind = "julia", project = <dir or "">, load_path = { ... }, deps = { dirs of the manifest's path dependencies }, env = <the kernelspec's env> }
--   R      { kind = "r", home = <R.home()>, ver = "<major> <minor> <platform>", paths = { ... .libPaths() ... }, env = <the kernelspec's env> }
-- or (nil, err) when there is no answer. A remote notebook has none (cb(nil, "remote"),
-- with no log line). `lang` is "julia" or "r".
function EV.probe(nb, lang, cb, tries)
  tries = tries or 0
  if nb.alias then
    vim.schedule(function() cb(nil, "remote") end)
    return
  end
  local J = require("jupynvim")
  local cl = J._live_client and J._live_client(nb)
  if not cl then
    vim.schedule(function() cb(nil, "no backend") end)
    return
  end
  local name = kernel_name_of(nb)
  local cwd = nb.path and vim.fn.fnamemodify(nb.path, ":h") or vim.fn.getcwd()
  cl:call("list_kernels", {}, function(err, specs)
    if err then return cb(nil, "list_kernels: " .. tostring(err)) end
    local spec = find_spec(specs, name, lang == "julia" and "julia" or "r")
    if not spec then
      Log.warn(("lsp env: no kernelspec %s for this %s notebook; its language servers start without the kernel's environment")
        :format(tostring(name), lang))
      return cb(nil, "no kernelspec")
    end
    run_probe(lang, spec, cwd, function(result, e)
      -- a kernel started while this was asking: its kernelspec is the one that counts
      if kernel_name_of(nb) ~= name and tries < 3 then return EV.probe(nb, lang, cb, tries + 1) end
      cb(result, e)
    end)
  end)
end

-- ---------- applying the answer to a server config ----------

-- What an R server is handed of its kernel's R: the key it is started with
-- (what a later answer is compared to) and the R_LIBS to give it (nil: none).
-- `kres` is the kernel's R, `sres` the server's own (EV.probe, EV.server_r).
-- The same R (the same home, version and platform): the server's own libraries,
-- in its own order, then the kernel's that are not among them, joined by ":",
-- which is the key too. Another R: no libraries, the key names the kernel's
-- home. One of the two missing: no libraries, the key is "".
local function r_handover(kres, sres)
  if type(kres) ~= "table" or type(sres) ~= "table" then return "", nil end
  if kres.home ~= sres.home or kres.ver ~= sres.ver then return "other-r:" .. tostring(kres.home), nil end
  local libs, seen = {}, {}
  for _, list in ipairs({ sres.paths or {}, kres.paths or {} }) do
    for _, p in ipairs(list) do
      if not seen[p] then
        seen[p] = true
        libs[#libs + 1] = p
      end
    end
  end
  local joined = table.concat(libs, ":")
  return joined, joined ~= "" and joined or nil
end

-- The key a server is started with: what a later answer is compared to.
-- Julia: the project's directory ("" when none). R: r_handover's key (`sres` is
-- the answer of the server's own R).
function EV.env_key(lang, result, sres)
  if type(result) ~= "table" then return nil end
  if lang == "julia" then return result.project or "" end
  return (r_handover(result, sres))
end

local function inside(dir, folder)
  return dir == folder or dir:sub(1, #folder + 1) == folder .. "/"
end

local function folder(path)
  return { uri = vim.uri_from_fname(path), name = path }
end

local function guess_julia_env()
  local home = vim.env.HOME or os.getenv("HOME")
  if not home then return nil end
  local entries = vim.fn.glob(home .. "/.julia/environments/v*", true, true)
  table.sort(entries, function(a, b) return a > b end) -- newest first
  if entries[1] and vim.fn.isdirectory(entries[1]) == 1 then return entries[1] end
  return nil
end

local function apply_julia(cfg, result, root)
  local proj = type(result) == "table" and result.project ~= "" and result.project or nil
  local cmd = cfg.cmd
  local first = type(cmd) == "table" and basename(cmd[1]) or ""
  if proj then
    if type(cmd) == "table" then
      if first == "julia-lsp" then
        -- Mason's wrapper: the environment is its argument
        cfg.cmd = { cmd[1], proj }
      elseif first:find("^julia") and (vim.tbl_contains(cmd, "-e") or vim.tbl_contains(cmd, "--eval")) then
        -- nvim-lspconfig's `julia ... -e "using LanguageServer; ..."`: choose_env()
        -- reads the first argument of the script
        local c = vim.deepcopy(cmd)
        c[#c + 1] = proj
        cfg.cmd = c
      end
    elseif type(cmd) == "function" then
      -- mason-lspconfig's: it reads the environment from the config
      cfg.julia_env_path = proj
    end
    -- LanguageServer.jl 6.x reads a developed package only from a workspace folder
    local folders = {}
    local function add(path)
      for _, f in ipairs(folders) do
        if inside(path, f) then return end
      end
      folders[#folders + 1] = path
    end
    if root and root ~= "" then folders[1] = root end
    if proj ~= root then folders[#folders + 1] = proj end
    for _, d in ipairs(result.deps or {}) do add(d) end
    local list = {}
    for _, f in ipairs(folders) do list[#list + 1] = folder(f) end
    for _, f in ipairs(type(cfg.workspace_folders) == "table" and cfg.workspace_folders or {}) do
      local dup = false
      for _, g in ipairs(list) do if g.uri == f.uri then dup = true end end
      if not dup then list[#list + 1] = f end
    end
    cfg.workspace_folders = list
    cfg._jnv_env = proj
  else
    -- no project known: Mason's wrapper refuses to start without an environment
    -- path, so the newest ~/.julia/environments/v* stands in for it
    if type(cmd) == "table" and first == "julia-lsp" and #cmd == 1 then
      local g = cfg.julia_env_path or guess_julia_env()
      if g then cfg.cmd = { cmd[1], vim.fn.expand(g) } end
    elseif type(cmd) == "function" and not cfg.julia_env_path then
      cfg.julia_env_path = guess_julia_env()
    end
    cfg._jnv_env = ""
  end
  -- JULIA_PROJECT is never set (6.0.1's choose_env turns it into the Project.toml
  -- file, which starts no indexing). JULIA_LOAD_PATH is the kernel's, with a
  -- trailing ":" so Julia's own entries stay and the server's packages load.
  local lp = type(result) == "table" and type(result.env) == "table" and result.env.JULIA_LOAD_PATH
  if type(lp) == "string" and lp ~= "" then
    if lp:sub(-1) ~= ":" then lp = lp .. ":" end
    cfg.cmd_env = vim.tbl_extend("force", cfg.cmd_env or {}, { JULIA_LOAD_PATH = lp })
  end
end

-- An R kernel of another R than the server's: said once per notebook and kernel R.
local function note_other_r(nb, kres, sres)
  local noted = nb and nb._jnv_r_noted
  if nb then
    noted = noted or {}
    nb._jnv_r_noted = noted
    if noted[kres.home] then return end
    noted[kres.home] = true
  end
  Log.info(("lsp: the R kernel runs %s %s, the R language server %s %s: the kernel's libraries are not given to the server")
    :format(kres.home, kres.ver, sres.home, sres.ver))
end

-- `kres` is the kernel's R (EV.probe), `sres` the server's own (EV.server_r),
-- `nb` the notebook (what the INFO line is said once for).
local function apply_r(cfg, kres, sres, nb)
  local key, libs = r_handover(kres, sres)
  if libs then cfg.cmd_env = vim.tbl_extend("force", cfg.cmd_env or {}, { R_LIBS = libs }) end
  cfg._jnv_env = key
  -- what a later kernel is compared to (EV.change): the server's own R does not change with the kernel
  cfg._jnv_sres = sres
  if key:sub(1, 8) == "other-r:" then note_other_r(nb, kres, sres) end
end

-- EV.apply(cfg, name, ft, result, root, extra): the kernel's environment in the
-- config of one server, right before lsp.start, once the root is known. `result`
-- is what EV.probe gave (nil: none, the server starts without it). `extra` is
-- for an R server: { server = what EV.server_r gave (nil: none), nb = the notebook }.
function EV.apply(cfg, name, ft, result, root, extra)
  local lang = EV.env_language(name, ft, cfg.filetypes)
  extra = extra or {}
  if lang == "julia" then apply_julia(cfg, result, root)
  elseif lang == "r" then apply_r(cfg, result, extra.server, extra.nb) end
end

-- ---------- a kernel that started ----------

-- A client that EV.apply started (its config holds the key) for a server of `lang`.
local function env_client(client, lang, ft)
  local cfg = client.config or {}
  return cfg._jnv_env ~= nil and EV.env_language(client.name, ft, cfg.filetypes) == lang
end

-- M.attach says that it asks for a probe (+1) and that the answer is in (-1), and
-- which client it started: a kernel that starts then knows whether any server of
-- the notebook waits for its environment. A notebook with no Julia or R server asks
-- nothing of the backend at a kernel start.
function EV.pending(nb, delta)
  nb._jnv_env_pending = math.max(0, (nb._jnv_env_pending or 0) + delta)
end
function EV.started(nb, id)
  nb._jnv_env_ids = nb._jnv_env_ids or {}
  nb._jnv_env_ids[id] = true
end

-- The clients of `nb` that were started with an environment: those attached to
-- the buffer and those started and not attached yet (a server attaches once it has
-- initialized, which takes a Julia server seconds).
local function env_clients(buf, nb, lang, ft)
  local out, seen = {}, {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if env_client(c, lang, ft) then out[#out + 1] = c; seen[c.id] = true end
  end
  for id in pairs(nb._jnv_env_ids or {}) do
    local c = vim.lsp.get_client_by_id(id)
    if not c or c:is_stopped() then
      nb._jnv_env_ids[id] = nil
    elseif not seen[id] and env_client(c, lang, ft) then
      out[#out + 1] = c
    end
  end
  return out
end

-- The servers of `buf` that were started with another environment than `result`
-- stop, and the notebook attaches again, which starts them with it. A server
-- another notebook still uses stays for that one: this notebook's own is
-- started beside it (the next attach reuses a server only when its environment is
-- the same).
function EV.change(buf, nb, lang, result)
  if type(result) ~= "table" then return end
  local ft = nb.notebook_meta and nb.notebook_meta.language
  local stale = {}
  for _, c in ipairs(env_clients(buf, nb, lang, ft)) do
    -- an R server's key depends on its own R too, which it was started with
    if c.config._jnv_env ~= EV.env_key(lang, result, c.config._jnv_sres) then stale[#stale + 1] = c end
  end
  if #stale == 0 then return end
  for _, c in ipairs(stale) do
    if c.attached_buffers and c.attached_buffers[buf] then pcall(vim.lsp.buf_detach_client, buf, c.id) end
    if next(c.attached_buffers or {}) == nil and not c:is_stopped() then c:stop() end
    if nb._jnv_env_ids then nb._jnv_env_ids[c.id] = nil end
  end
  require("jupynvim.lsp").attach(buf, ft, nb.kernel_python_path, nb.kernel_extra_paths)
end

-- The kernel of `nb` started (a start, a restart or a recovery's, its reply or
-- the note that came before it): `info` has kernel_name, language and, in the
-- reply, argv. Julia and R servers restart when the environment is another
-- one. A Python server learns the interpreter elsewhere: M._after_paint gives
-- it at the attach, and the start's and restart's replies (init.lua,
-- sync_kernel_python) when the kernel changes it, with the directories of its
-- site-packages from backend/probes.lua.
function EV.on_kernel(buf, nb, info)
  if type(nb) ~= "table" or nb.alias then return end
  info = type(info) == "table" and info or {}
  if type(info.kernel_name) == "string" and info.kernel_name ~= "" then nb._jnv_kernel_name = info.kernel_name end
  local ft = nb.notebook_meta and nb.notebook_meta.language
  -- one answer at a time: a later start supersedes an earlier one still asking
  nb._jnv_env_gen = (nb._jnv_env_gen or 0) + 1
  local gen = nb._jnv_env_gen
  local Notebook = require("jupynvim.notebook")
  local function current()
    return gen == nb._jnv_env_gen and vim.api.nvim_buf_is_valid(buf) and Notebook.get(buf) == nb
  end
  if ft == "julia" or ft == "r" then
    -- no server of the notebook waits for it: nothing to ask (a server that starts
    -- later asks for itself, with the kernel's name recorded above)
    if (nb._jnv_env_pending or 0) == 0 and #env_clients(buf, nb, ft, ft) == 0 then return end
    EV.probe(nb, ft, function(result)
      if current() then EV.change(buf, nb, ft, result) end
    end)
  end
end

return EV
