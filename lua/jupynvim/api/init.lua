-- jupynvim.api: kernels of its own, from any buffer.
--
--   local api = require("jupynvim.api")
--   api.kernel.start({ language = "python" }, function(err, kernel)
--     kernel:execute("1 + 1", { on_output = function(out) print(api.output_text(out)) end })
--   end)
--
-- The API runs code, completes and inspects, interrupts, restarts and shuts a
-- kernel down, and tells of its state. It has no document operation, no
-- keymap and draws nothing. docs/api.md is its reference; the version it
-- states is the one `version()` returns.

local M = {}

local VERSION = "1.0.0"

---The API's version (semantic versioning: a minor version adds, a major one
---may break).
---@return vim.Version
function M.version()
  return vim.version.parse(VERSION)
end

local function join(v)
  if type(v) == "table" then return table.concat(v) end
  if type(v) == "string" then return v end
  return ""
end

-- Escape sequences out: CSI (colors, cursor moves) and OSC (titles, links),
-- the OSC ended by BEL or by ST. An OSC with no end stays as it is.
local function strip_escapes(s)
  if not s:find("\27", 1, true) then return s end
  s = s:gsub("\27%[[0-?]*[ -/]*[@-~]", "")
  if not s:find("\27]", 1, true) then return s end
  local out, i = {}, 1
  while true do
    local a = s:find("\27]", i, true)
    if not a then
      out[#out + 1] = s:sub(i)
      break
    end
    out[#out + 1] = s:sub(i, a - 1)
    local bel = s:find("\7", a + 2, true)
    local st = s:find("\27\\", a + 2, true)
    local stop, width
    if bel and (not st or bel < st) then
      stop, width = bel, 1
    elseif st then
      stop, width = st, 2
    end
    if not stop then
      out[#out + 1] = s:sub(a)
      break
    end
    i = stop + width
  end
  return table.concat(out)
end

-- A carriage return rewinds the line (a progress bar): per line the text
-- after the last one stays, and a trailing one (a CRLF) is dropped. The
-- pattern is anchored, so a long line costs one pass: unanchored, a line with
-- no "\r" in an output that has one elsewhere was tried from every byte.
local function resolve_returns(s)
  if not s:find("\r", 1, true) then return s end
  local lines = vim.split(s, "\n", { plain = true })
  for i, line in ipairs(lines) do
    line = line:gsub("\r$", "")
    lines[i] = line:match("^.*\r(.*)$") or line
  end
  return table.concat(lines, "\n")
end

---The text of an output: a stream's text, an error's traceback (or
---`ename: evalue`), a result's `text/plain` (or `[<first mime type>]`), with
---the escape sequences removed and carriage returns resolved. With
---`opts.keep_cr` the carriage returns stay as they came, for a client that
---joins the outputs of a run into one text and resolves them over it.
---@param output jupynvim.api.Output
---@param opts? { keep_cr?: boolean }
---@return string
function M.output_text(output, opts)
  if type(output) ~= "table" then return "" end
  local text
  if output.output_type == "stream" then
    text = join(output.text)
  elseif output.output_type == "error" then
    if type(output.traceback) == "table" and #output.traceback > 0 then
      text = table.concat(output.traceback, "\n")
    else
      text = tostring(output.ename or "") .. ": " .. tostring(output.evalue or "")
    end
  else
    local data = output.data
    if type(data) ~= "table" then
      text = ""
    elseif data["text/plain"] ~= nil then
      text = join(data["text/plain"])
    else
      local mimes = {}
      for mime in pairs(data) do mimes[#mimes + 1] = mime end
      table.sort(mimes)
      text = mimes[1] and ("[" .. mimes[1] .. "]") or ""
    end
  end
  text = strip_escapes(text)
  if type(opts) == "table" and opts.keep_cr then return text end
  return resolve_returns(text)
end

---The kernels: `start`, `find` and `list`.
M.kernel = require("jupynvim.api.kernel")

return M
