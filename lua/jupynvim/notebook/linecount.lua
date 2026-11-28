-- The number of lines of a file, as io.lines would count them (each "\n" ends
-- one, and text after the last "\n" is one more; "\r" is part of a line), with
-- no Lua string of the file: the read before a notebook's open (BufReadCmd)
-- needs only the count, and a notebook of plots is megabytes of base64 that
-- io.lines put into Lua strings, one a line.
--
-- With LuaJIT's FFI the file is read in 1 MiB blocks into one malloc'd buffer
-- and the newlines are found with memchr. Without it (a Neovim built on PUC
-- Lua), vim.uv.fs_read reads the same blocks and a plain string.find counts.
--
--   require("jupynvim.notebook.linecount").count(path) -> n | nil
--
-- nil when the file cannot be opened or read (the caller then does what it
-- did with no file).

local M = {}

local BLOCK = 1048576

local C
do
  local ok, ffi = pcall(require, "ffi")
  if ok then
    pcall(ffi.cdef, [[
      void *memchr(const void *s, int c, size_t n);
      void *malloc(size_t n);
      void free(void *p);
      int open(const char *path, int flags, ...);
      long read(int fd, void *buf, size_t n);
      int close(int fd);
    ]])
    local okc = pcall(function() return ffi.C.memchr ~= nil and ffi.C.read ~= nil and ffi.C.open ~= nil end)
    if okc then C = { ffi = ffi, lib = ffi.C } end
  end
end

-- (a spec turns the FFI path off with false to run the fallback)
M._ffi = C ~= nil

local function count_ffi(path)
  local ffi, lib = C.ffi, C.lib
  -- O_RDONLY is 0 on every system Neovim runs on with LuaJIT
  local fd = lib.open(path, 0)
  if fd < 0 then return nil end
  local buf = lib.malloc(BLOCK)
  if buf == nil then
    lib.close(fd)
    return nil
  end
  local n, last, failed = 0, 10, false
  local base = ffi.cast("const char *", buf)
  while true do
    local got = tonumber(lib.read(fd, buf, BLOCK))
    if got == nil or got < 0 then failed = true; break end
    if got == 0 then break end
    local p, e = base, base + got
    last = base[got - 1]
    while p < e do
      local q = lib.memchr(p, 10, e - p)
      if q == nil then break end
      n = n + 1
      p = ffi.cast("const char *", q) + 1
    end
  end
  lib.free(buf)
  lib.close(fd)
  if failed then return nil end
  if last ~= 10 then n = n + 1 end
  return n
end

local function count_lua(path)
  local uv = vim.uv or vim.loop
  local fd = uv.fs_open(path, "r", 0)
  if not fd then return nil end
  local n, off, last = 0, 0, "\n"
  while true do
    local s = uv.fs_read(fd, BLOCK, off)
    if s == nil then uv.fs_close(fd); return nil end
    if #s == 0 then break end
    off = off + #s
    last = s:sub(-1)
    local pos = 1
    while true do
      local i = s:find("\n", pos, true)
      if not i then break end
      n = n + 1
      pos = i + 1
    end
  end
  uv.fs_close(fd)
  if last ~= "\n" then n = n + 1 end
  return n
end

function M.count(path)
  if type(path) ~= "string" or path == "" then return nil end
  if M._ffi and C then
    local ok, n = pcall(count_ffi, path)
    if ok then return n end
  end
  local ok, n = pcall(count_lua, path)
  if ok then return n end
  return nil
end

return M
