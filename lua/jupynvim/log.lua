-- The Lua side's log: stdpath("cache")/jupynvim/lua.log.
--
-- The log is capped at 5 MiB. A write that would take it past the cap first
-- copies its newest lines (at most the cap, from a line start) to lua.log.1
-- and then empties lua.log. The file is emptied in place and never renamed,
-- so every Neovim that has it open goes on appending to the same file. A
-- line over 65536 bytes is cut and says how much was cut. New files are
-- private (0600). A path that is there and is not a regular file (a FIFO, a
-- socket, a directory, a device) is never opened: this Neovim then logs to
-- no file.
local M = {}
local uv = vim.uv

local CAP = 5 * 1024 * 1024
local LINE_MAX = 65536
local cap = CAP

local cache = vim.fn.stdpath("cache") .. "/jupynvim"
-- This runs as the plugin loads, in every Neovim started at that moment, and
-- mkdir stops with an error when another process makes a parent first. So
-- it tries once per level, as install.lua's _make_dir does; that module is
-- not loaded yet, and a log that cannot be written is no reason to fail.
for _ = 0, select(2, cache:gsub("/", "")) do
  pcall(vim.fn.mkdir, cache, "p")
  if vim.fn.isdirectory(cache) == 1 then break end
end
local path = cache .. "/lua.log"
-- The one descriptor: every write appends through it, and a rotation reads
-- the newest lines back through it, so the path is opened once. `off` is
-- set when the path turned out to be something other than a regular file.
local fd, off = nil, false

local function open()
  if fd or off then return fd end
  local st = uv.fs_stat(path)
  if st and st.type ~= "file" then
    off = true
    return nil
  end
  fd = uv.fs_open(path, "a+", 384)
  return fd
end

-- The newest bytes of a log of `size` bytes, at most the cap, from the
-- first line start among them; nil when fewer are there than `size` says
-- (the log has shrunk: another process has just rotated it).
local function newest(size)
  local from = size > cap and size - cap or 0
  -- The byte before `from` tells whether `from` is a line start itself.
  local at = from > 0 and from - 1 or 0
  local data = uv.fs_read(fd, size - at, at)
  if not data or #data < size - at then return nil end
  if from > 0 then
    local nl = data:find("\n", 1, true)
    data = nl and data:sub(nl + 1) or ""
  end
  return data
end

-- Runs before a write that would take the log past the cap: the newest
-- lines go to lua.log.1 (written beside it as lua.log.1.<pid>, then
-- renamed over it) and the log is emptied. A log that has shrunk since its
-- `size` was read was rotated by another process a moment ago: that copy
-- stands, and nothing is emptied. A copy that cannot be written, or cannot
-- take the place of lua.log.1, is removed and leaves the old lua.log.1 as
-- it is; the log is emptied all the same, so it stays bounded.
local function rotate(size)
  local data = newest(size)
  if not data then return end
  local part = path .. ".1." .. uv.os_getpid()
  uv.fs_unlink(part)
  local out = uv.fs_open(part, "wx", 384)
  local saved = false
  if out then
    saved = uv.fs_write(out, data) == #data
    uv.fs_close(out)
  end
  local st = uv.fs_fstat(fd)
  if not st or st.size < size then
    uv.fs_unlink(part)
    return
  end
  if not (saved and uv.fs_rename(part, path .. ".1")) then uv.fs_unlink(part) end
  uv.fs_ftruncate(fd, 0)
end

-- `line` (with its newline) cut to LINE_MAX bytes before the newline, less
-- up to three so that no UTF-8 character is cut in half, then how much was
-- cut.
local function cut(line)
  local len, keep = #line - 1, LINE_MAX
  while keep > LINE_MAX - 3 do
    local b = line:byte(keep + 1)
    if b < 0x80 or b >= 0xC0 then break end
    keep = keep - 1
  end
  return line:sub(1, keep) .. (" [cut %d bytes]\n"):format(len - keep)
end

local levels = { trace = 0, debug = 1, info = 2, warn = 3, error = 4 }
local current = levels.info

function M.set_level(name)
  current = levels[name] or levels.info
end

local function write(level, msg)
  if levels[level] < current then return end
  if not open() then return end
  local line = string.format("[%s] [%s] %s\n", os.date("%H:%M:%S"), level, msg)
  if #line > LINE_MAX + 1 then line = cut(line) end
  -- The size is read before every write: other processes append too.
  local st = uv.fs_fstat(fd)
  if st and st.size > 0 and st.size + #line > cap then rotate(st.size) end
  uv.fs_write(fd, line)
end

function M.trace(...) write("trace", table.concat({ ... }, " ")) end
function M.debug(...) write("debug", table.concat({ ... }, " ")) end
function M.info(...)  write("info",  table.concat({ ... }, " ")) end
function M.warn(...)  write("warn",  table.concat({ ... }, " ")) end
function M.error(...) write("error", table.concat({ ... }, " ")) end

function M.path() return path end

-- For tests: another cap, in bytes.
function M._set_cap(n) cap = n end

return M
