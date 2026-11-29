-- The seven real language servers of the matrix, as vim.lsp.config tables, and
-- r_language_server_0318 (the R server of the library languageserver 0.3.18,
-- which answers a client shown the notebook under two names with both names;
-- it is not one of the seven and has no matrix run, only the answers cases).
--
--   local S = dofile("tests/lib/lsp/servers.lua")
--   S.available(dir)            name -> true for each server provisioned in dir
--   S.prepare_env(dir, name)    the process environment a run of that server and
--                               its kernel probes need (the macOS library path
--                               for julia; nothing for any other server)
--   S.config(name, dir, run)    the config table of one server; `run` is a
--                               private folder of this run (the Julia symbol
--                               store copy and depot live there)
--   S.julia_project(dir, run, fixtures)
--                               a private copy of the Julia kernel's project in
--                               <run>/kernelproj, with the JnvKernelOnly fixture
--                               inside it, and its notebooks folder
--   S.kernelspecs(dir, jp, run) writes the jnv-lsp-julia, jnv-lsp-r,
--                               jnv-lsp-r020 and jnv-lsp-r0318 kernelspecs under
--                               <jp>/kernels
--
-- `dir` is the folder tests/lib/lsp/provision.sh made. The R server and the R
-- kernels run the R it recorded (dir/r/R), whatever R a PATH puts first. Servers
-- run with a restricted PATH and no VIRTUAL_ENV or CONDA_PREFIX, so a package such as
-- numpy resolves only through the notebook's own interpreter. The open starts
-- the notebook's kernel, as it does for a user; the Julia and R kernelspecs
-- tell the plugin which project and library a notebook's kernel has, and no
-- check needs those kernels to come up.

local M = {}

M.names = { "pyright", "basedpyright", "pylsp", "ruff", "ty", "julials", "r_language_server" }

local function exe(p) return vim.fn.executable(p) == 1 end

local function read(p)
  local f = io.open(p, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function dirname(p) return vim.fn.fnamemodify(p, ":h") end

-- The R the R server and the R kernels run: the one provision.sh found on PATH (it records it in dir/r/R), so
-- that a PATH which puts another R first (the suite activates a conda env with its own R, which cannot load
-- packages built for this one: a segfault) changes neither; else the first R on PATH; nil without one.
local function r_exe(dir)
  local p = read(dir .. "/r/R")
  p = p and vim.trim(p) or ""
  if p ~= "" and vim.fn.executable(p) == 1 then return p end
  local e = vim.fn.exepath("R")
  return e ~= "" and e or nil
end

-- the dirs of the julia and R binaries (they stay reachable by name)
local function runtime_dirs(dir)
  local dirs = {}
  local function add(p)
    if p and p ~= "" then
      local d = dirname(p)
      if not vim.tbl_contains(dirs, d) then dirs[#dirs + 1] = d end
    end
  end
  add(vim.fn.exepath("julia"))
  local r = r_exe(dir)
  add(r)
  if r and vim.fn.executable(dirname(r) .. "/Rscript") == 1 then add(dirname(r) .. "/Rscript") end
  return dirs
end

function M.available(dir)
  return {
    pyright = exe(dir .. "/py/bin/pyright-langserver"),
    basedpyright = exe(dir .. "/py/bin/basedpyright-langserver"),
    pylsp = exe(dir .. "/py/bin/pylsp"),
    ruff = exe(dir .. "/py/bin/ruff"),
    ty = exe(dir .. "/py/bin/ty"),
    julials = vim.fn.exepath("julia") ~= "" and vim.fn.isdirectory(dir .. "/julia/ls") == 1
      and vim.fn.filereadable(dir .. "/julia/ls/Manifest.toml") == 1
      and vim.fn.isdirectory(dir .. "/julia/kernelproj") == 1,
    r_language_server = r_exe(dir) ~= nil and vim.fn.isdirectory(dir .. "/r/lib/languageserver") == 1
      and vim.fn.isdirectory(dir .. "/r/kernel-lib/jnvkernelonly") == 1,
    r_language_server_0318 = r_exe(dir) ~= nil and vim.fn.isdirectory(dir .. "/r/lib-0.3.18/languageserver") == 1
      and vim.fn.isdirectory(dir .. "/r/kernel-lib/jnvkernelonly") == 1,
  }
end

-- macOS strips DYLD_* variables from protected binaries only, so setting the
-- library path in this process reaches julia, its probes and its subprocesses.
-- Only a Julia run gets it: the same path sends R into a loop.
function M.prepare_env(dir, name)
  if name ~= "julials" then return end
  local d = read(dir .. "/julia/dyld.txt")
  if d then vim.env.DYLD_LIBRARY_PATH = vim.trim(d) end
end

function M.python_exe(dir) return dir .. "/pykernel/bin/python" end

local function py_env(dir)
  return {
    PATH = dir .. "/py/bin:/usr/bin:/bin",
    VIRTUAL_ENV = "",
    CONDA_PREFIX = "",
    PYRIGHT_PYTHON_CACHE_DIR = dir .. "/pyright-cache",
    PYTHONDONTWRITEBYTECODE = "1",
  }
end

local function copy_tree(src, dst)
  if vim.fn.isdirectory(dst) == 1 then return end
  vim.fn.mkdir(vim.fn.fnamemodify(dst, ":h"), "p")
  local cmd
  if vim.uv.os_uname().sysname == "Darwin" then cmd = { "cp", "-cR", src, dst }
  else cmd = { "cp", "-a", "--reflink=auto", src, dst } end
  local out = vim.fn.system(cmd)
  assert(vim.v.shell_error == 0, "cannot copy " .. src .. ": " .. tostring(out))
end

function M.config(name, dir, run)
  local py = py_env(dir)
  if name == "pyright" then
    return { cmd = { dir .. "/py/bin/pyright-langserver", "--stdio" }, cmd_env = py,
             filetypes = { "python" }, root_markers = { "pyrightconfig.json", "pyproject.toml" } }
  elseif name == "basedpyright" then
    return { cmd = { dir .. "/py/bin/basedpyright-langserver", "--stdio" }, cmd_env = py,
             filetypes = { "python" }, root_markers = { "pyrightconfig.json", "pyproject.toml" },
             settings = { basedpyright = { analysis = { typeCheckingMode = "standard" } } } }
  elseif name == "pylsp" then
    return { cmd = { dir .. "/py/bin/pylsp" }, cmd_env = py,
             filetypes = { "python" }, root_markers = { "pyproject.toml", "setup.py" } }
  elseif name == "ruff" then
    return { cmd = { dir .. "/py/bin/ruff", "server" }, cmd_env = py,
             filetypes = { "python" }, root_markers = { "pyproject.toml", "ruff.toml" } }
  elseif name == "ty" then
    return { cmd = { dir .. "/py/bin/ty", "server" }, cmd_env = py,
             filetypes = { "python" }, root_markers = { "ty.toml", "pyproject.toml" } }
  elseif name == "julials" then
    -- lspconfig's julials script: LanguageServer.jl 6.x from its own environment
    -- (here dir/julia/ls), then runserver() with the environment it would
    -- choose (JULIA_PROJECT, else a project above the cwd, else the default).
    -- The symbol store is a copy private to this run; the depot's first entry
    -- is private too, so a run never changes what provision.sh made.
    local store = run .. "/symstore"
    copy_tree(dir .. "/julia/symstore", store)
    -- MATRIX_INJECT=1 is the positive control for the kernel's environment: the
    -- kernel's project is the server's active project (runserver's env_path, what a
    -- `julia/setEnvironmentPath` does later) and a workspace folder, because
    -- LanguageServer.jl 6.x reads a developed package from the sources it finds
    -- in a workspace folder. JULIA_PROJECT in the environment does not do it:
    -- choose_env() reads it, but a notebook outside the project never gets indexed
    -- (a probe with the project in the environment started no indexing at all).
    local inject = vim.env.MATRIX_INJECT == "1"
    local env_arg = inject and ("%q"):format(run .. "/kernelproj") or "LanguageServer.choose_env()"
    local script = ([[
pushfirst!(LOAD_PATH, %q)
using LanguageServer
popfirst!(LOAD_PATH)
@info "Running language server" VERSION pwd()
LanguageServer.runserver(stdin, stdout, %s, nothing, %q)
]]):format(dir .. "/julia/ls", env_arg, store)
    local path = table.concat(vim.list_extend({ "/usr/bin", "/bin" }, runtime_dirs(dir)), ":")
    return {
      cmd = { vim.fn.exepath("julia"), "--startup-file=no", "--history-file=no", "-e", script },
      cmd_env = {
        PATH = path,
        JULIA_DEPOT_PATH = run .. "/jdepot:" .. dir .. "/julia/depot",
        JULIA_PKG_OFFLINE = "true",
        JULIA_PKG_PRECOMPILE_AUTO = "0",
      },
      filetypes = { "julia" },
      root_markers = { "Project.toml", "JuliaProject.toml" },
      workspace_folders = inject and { { uri = vim.uri_from_fname(run .. "/kernelproj"), name = "kernelproj" } } or nil,
    }
  elseif name == "r_language_server" or name == "r_language_server_0318" then
    local path = table.concat(vim.list_extend({ "/usr/bin", "/bin" }, runtime_dirs(dir)), ":")
    return {
      cmd = { r_exe(dir) or "R", "--no-echo", "-e", "languageserver::run()" },
      cmd_env = { PATH = path,
                  -- the library whose languageserver the server runs: 0.3.20 (lib) or 0.3.18 (lib-0.3.18,
                  -- which holds that package alone: what it imports comes from lib, as at its install,
                  -- not from whatever R's own library has)
                  R_LIBS_USER = name == "r_language_server" and (dir .. "/r/lib")
                    or (dir .. "/r/lib-0.3.18:" .. dir .. "/r/lib"),
                  -- MATRIX_INJECT=1: the positive control, the kernel's library handed to the server
                  R_LIBS = vim.env.MATRIX_INJECT == "1" and (dir .. "/r/kernel-lib") or "" },
      filetypes = { "r", "rmd", "quarto" },
      root_markers = { ".git", "DESCRIPTION" },
    }
  end
  error("unknown server " .. tostring(name))
end

-- The Julia kernel's project for one run, <run>/kernelproj: Project.toml and
-- Manifest.toml of dir/julia/kernelproj, and the JnvKernelOnly fixture package
-- inside it (the manifest's path dependency is made relative). LanguageServer.jl
-- 6.x reads a developed package from the sources of a workspace folder, so the
-- package lives in the folder the server's workspace holds. `fixtures` is
-- tests/fixtures/lsp. The notebook's folder is <run>/kernelproj/notebooks.
function M.julia_project(dir, run, fixtures)
  local proj = run .. "/kernelproj"
  vim.fn.mkdir(proj .. "/notebooks", "p")
  for _, f in ipairs({ "Project.toml", "Manifest.toml" }) do
    local data = assert(read(dir .. "/julia/kernelproj/" .. f))
    if f == "Manifest.toml" then
      local n
      data, n = data:gsub('path = "[^"\n]*JnvKernelOnly"', 'path = "JnvKernelOnly"')
      assert(n == 1, "the kernel project's manifest names the JnvKernelOnly fixture by path")
    end
    local fh = assert(io.open(proj .. "/" .. f, "w"))
    fh:write(data)
    fh:close()
  end
  vim.fn.mkdir(proj .. "/JnvKernelOnly/src", "p")
  for _, f in ipairs({ "Project.toml", "src/JnvKernelOnly.jl" }) do
    local fh = assert(io.open(proj .. "/JnvKernelOnly/" .. f, "w"))
    fh:write(assert(read(fixtures .. "/julia/JnvKernelOnly/" .. f)))
    fh:close()
  end
  return proj
end

-- kernelspecs the plugin finds through JUPYTER_PATH: a Julia kernel whose
-- project holds the JnvKernelOnly fixture, and an R kernel whose library
-- holds jnvkernelonly. The open starts them; no check needs them to come up.
function M.kernelspecs(dir, jupyter_path, run)
  local function put(name, spec)
    local d = jupyter_path .. "/kernels/" .. name
    vim.fn.mkdir(d, "p")
    local f = assert(io.open(d .. "/kernel.json", "w"))
    f:write(vim.json.encode(spec))
    f:close()
  end
  put("jnv-lsp-julia", {
    argv = { vim.fn.exepath("julia") ~= "" and vim.fn.exepath("julia") or "julia", "-i", "--color=yes",
             "--project=" .. (run and (run .. "/kernelproj") or (dir .. "/julia/kernelproj")), "kernel.jl", "{connection_file}" },
    display_name = "Julia (jnv lsp)", language = "julia",
  })
  put("jnv-lsp-r", {
    argv = { r_exe(dir) or "R", "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" },
    display_name = "R (jnv lsp)", language = "R",
    env = { R_LIBS = dir .. "/r/kernel-lib" },
  })
  -- an R kernel whose libraries lead with the one that holds languageserver 0.3.20: whichever way the
  -- server's libraries and the kernel's are put together, the package the server loads is 0.3.20
  -- (and one whose libraries lead with the one that holds languageserver 0.3.18)
  put("jnv-lsp-r0318", {
    argv = { r_exe(dir) or "R", "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" },
    display_name = "R (jnv lsp, languageserver 0.3.18)", language = "R",
    env = { R_LIBS = dir .. "/r/lib-0.3.18:" .. dir .. "/r/kernel-lib" },
  })
  put("jnv-lsp-r020", {
    argv = { r_exe(dir) or "R", "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" },
    display_name = "R (jnv lsp, languageserver 0.3.20)", language = "R",
    env = { R_LIBS = dir .. "/r/lib:" .. dir .. "/r/kernel-lib" },
  })
end

return M
