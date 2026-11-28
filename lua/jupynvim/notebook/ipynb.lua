-- The .ipynb writer of the editor. M.encode gives the bytes the backend writes
-- for the same model after restore_session and save: the same key order as
-- Cell::to_json, serde_json's pretty layout and string escapes, and
-- serde_json's float text (zmij, the float writer of serde_json 1.0.149).
-- Without a file tree every nested object's keys are sorted (nbformat's own
-- writer order). With the tree of the file the write replaces (M.read_tree),
-- every value that is the same content as the file's value at the same place
-- keeps the file's form: its key order, 1.0 against 1, the line breaks and
-- list form of image data (the same rules as core/src/notebook/fileform.rs); a
-- changed value is the editor's, in the file's place. M.int_patches names the
-- numbers Neovim's msgpack encoder writes wrong, which the backend puts back.
-- M.write_file replaces a file atomically, so a crash in the middle of a
-- write leaves the old file, not a half-written one; a file a rename would not
-- keep as it is (a hard link, another owner's, one in a folder that cannot be
-- written to) is written in place, as the backend writes it.
local M = {}

local NULL = vim.NIL
local EMPTY_MT = getmetatable(vim.empty_dict())
local TWO63, TWO64 = 2 ^ 63, 2 ^ 64

-- Marks a table that is already an ordered list of { key, value, as_object }
-- entries, so the writer keeps the key order it was given.
local ENTRIES = {}

-- Marks a number read from a file: { [NUMBER] = "<the token as written>" }.
-- The writer prints it as serde_json prints the number it parses from the
-- token, so 1.0 stays 1.0 and 9007199254740993 stays what the file holds.
local NUMBER = {}

-- The metatable of an empty array read from a file. The writer's flag for the
-- fields that are objects (metadata, an output's data) turns an empty plain
-- table into {}; the file's own empty array is [] whatever the flag says. A
-- table the editor made, with no metatable, still follows the flag.
local FILE_ARRAY_MT = {}

-- The image types of an output's data whose base64 text keeps the file's form
-- when it is the same data (its line breaks, its list form): the raster types
-- of the editor's one list, Image.MIMES (SVG is text). The backend's restore
-- takes the same set (core/src/notebook/fileform.rs, lazy::RASTER_MIMES).
M.B64_IMAGE = {}
for _, mime in ipairs(require("jupynvim.notebook.image").MIMES) do
  if mime ~= "image/svg+xml" then M.B64_IMAGE[mime] = true end
end

-- Bytewise key order, which serde_json's sort_keys uses. Lua's `<` compares
-- with the locale's collation in some builds, so it is not used.
local function key_less(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    local x, y = a:byte(i), b:byte(i)
    if x ~= y then return x < y end
  end
  return #a < #b
end

local JESC = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

-- serde_json escapes quotes, backslashes and the control characters below
-- 0x20. DEL and everything from 0x80 on are written as they are.
local function enc_string(s)
  if not s:find('[%z\1-\31"\\]') then return '"' .. s .. '"' end
  local body = s:gsub('[%z\1-\31"\\]', function(c)
    return JESC[c] or string.format("\\u%04x", c:byte())
  end)
  return '"' .. body .. '"'
end

-- The shortest digits of x, chosen as serde_json's float writer (zmij)
-- chooses them: the fewest significant digits that read back as x; among
-- those the closest to x; of two equally close, the one whose last digit is
-- even. string.format alone does not give this: at an exact power of two the
-- closest candidate can miss while the next one up reads back, and some
-- LuaJIT builds round an exact tie up.
local unpack = unpack or table.unpack
local FMT = {}
for p = 0, 17 do FMT[p] = "%." .. p .. "e" end

local function parse(s)
  local sign, int, frac, exp = s:match("^(%-?)(%d)%.?(%d*)e([-+]%d+)$")
  return sign, int .. frac, tonumber(exp)
end

-- One unit more in the last digit, carrying ("199", 0 -> "200", 0; "99", 0 -> "10", 1).
local function bump(digits, e)
  local t = { digits:byte(1, -1) }
  local i = #t
  while i >= 1 and t[i] == 57 do t[i] = 48; i = i - 1 end
  if i >= 1 then
    t[i] = t[i] + 1
  else
    table.insert(t, 1, 49); t[#t] = nil; e = e + 1
  end
  return string.char(unpack(t)), e
end

local function value(sign, digits, e)
  return tonumber(sign .. digits:sub(1, 1) .. "." .. digits:sub(2) .. "e" .. e)
end

-- The (p + 1)-digit form of x, or nil when no (p + 1)-digit value reads back as x.
local function candidate(x, p, pow2, dyadic)
  if dyadic then
    -- An exact tie: x has exactly p + 2 significant digits and the last is 5.
    -- Only possible when x * 2^25 is an integer: the tie is D / 10^k with
    -- D < 10^18 and 5^k dividing D, so k <= 25.
    local tsign, td, te = parse(string.format(FMT[p + 1], x))
    local k = p + 1 - te
    if td:byte(-1) == 53 and k >= 1 then
      local scaled = math.ldexp(x, k)
      if scaled == math.floor(scaled) then
        local lo, le = td:sub(1, -2), te
        local hi, he = bump(lo, le)
        local lo_ok = value(tsign, lo, le) == x
        local hi_ok = value(tsign, hi, he) == x
        if lo_ok and hi_ok then
          if (hi:byte(-1) - 48) % 2 == 0 then return tsign, hi, he end
          return tsign, lo, le
        end
        if lo_ok then return tsign, lo, le end
        if hi_ok then return tsign, hi, he end
        return nil
      end
    end
  end
  local s = string.format(FMT[p], x)
  local sign, digits, e = parse(s)
  local v = tonumber(s)
  if v == x then return sign, digits, e end
  -- At an exact power of two the interval that reads back as x is twice as
  -- wide above x as below it.
  if pow2 and math.abs(v) < math.abs(x) then
    local up, ue = bump(digits, e)
    if value(sign, up, ue) == x then return sign, up, ue end
  end
  return nil
end

-- sign ("" or "-"), the digits without trailing zeros, the decimal exponent.
local function shortest(x)
  local m = math.frexp(x)
  local pow2 = m == 0.5 or m == -0.5
  local scaled = math.ldexp(x, 25)
  local dyadic = scaled == math.floor(scaled)
  -- Whether some n-digit value reads back as x only grows with n, so a
  -- binary search over p = n - 1 in 0..16 finds the fewest.
  local lo, hi = 0, 16
  local bs, bd, be
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    local s, d, e = candidate(x, mid, pow2, dyadic)
    if s then
      hi, bs, bd, be = mid, s, d, e
    else
      lo = mid + 1
    end
  end
  if not bs then bs, bd, be = candidate(x, 16, pow2, dyadic) end
  if not bs then error("ipynb: no shortest form for " .. tostring(x)) end
  bd = bd:gsub("0+$", "")
  if bd == "" then bd = "0" end
  return bs, bd, be
end

-- The exponent of an exponent form: always signed, no leading zeros
-- (1e+20, 1.5e+300, 1e-7, 5e-324).
local function exp_text(n)
  return (n < 0 and "-" or "+") .. tostring(math.abs(n))
end

-- zmij's layout (the float writer of serde_json 1.0.149) for a float that is
-- not written as an integer: the point goes after kk digits when
-- 0 < kk <= 16, a leading "0." when -5 < kk <= 0, and an exponent form
-- otherwise.
local function fmt_float(x)
  local sign, digits, e = shortest(x)
  local len = #digits
  local kk = e + 1
  local body
  if kk > 0 and kk <= 16 then
    if len <= kk then
      body = digits .. string.rep("0", kk - len) .. ".0"
    else
      body = digits:sub(1, kk) .. "." .. digits:sub(kk + 1)
    end
  elseif kk > -5 and kk <= 0 then
    body = "0." .. string.rep("0", -kk) .. digits
  elseif len == 1 then
    body = digits .. "e" .. exp_text(kk - 1)
  else
    body = digits:sub(1, 1) .. "." .. digits:sub(2) .. "e" .. exp_text(kk - 1)
  end
  return sign .. body
end

-- An integral value between -2^63 and 2^64 is written as an integer, as the
-- backend reads it (the editor sends such numbers as integers); -0 is 0.
local function fmt_number(x)
  if x ~= x or x == math.huge or x == -math.huge then
    error("ipynb: cannot encode " .. tostring(x))
  end
  if x == 0 then return "0" end
  if x == math.floor(x) and x >= -TWO63 and x < TWO64 then
    return string.format("%.0f", x)
  end
  return fmt_float(x)
end

-- A number token read from a file, as serde_json writes the number it parses
-- from it: an integer token within u64 (no sign) or i64 (negative) as it is;
-- "-0" is the float -0.0 for serde_json; every other token (a fraction, an
-- exponent, an integer outside both ranges) is a float, written in the float
-- form, zero as 0.0 or -0.0 by the token's sign.
local U64_MAX, I64_MIN = "18446744073709551615", "9223372036854775808"

-- 10^0 to 10^308 as doubles: the table serde_json multiplies and divides by.
local POW10 = setmetatable({}, {
  __index = function(t, i)
    local v = tonumber("1e" .. i)
    t[i] = v
    return v
  end,
})

-- Whether the decimal digits s (no leading zero) are above u64::MAX.
local function above_u64(s)
  return #s > 20 or (#s == 20 and key_less(U64_MAX, s))
end

-- The double serde_json holds for a number token, or +-infinity when it
-- fails with "number out of range". serde_json (without its float_roundtrip
-- feature, as built here) does not round the decimal exactly: it reads the
-- digits as a u64 significand (at most 20 digits; later digits of a fraction
-- are dropped, later digits of an integer only raise the exponent), converts
-- that to a double and multiplies or divides it by a power of ten from a
-- table of doubles, in steps of 1e308 below 1e-308. That is off by one unit in
-- the last place for some tokens (0.12345678901234567 reads as
-- 0.12345678901234566), and it is the number the backend writes back, so the
-- writer follows the same steps.
local function token_value(tok)
  local neg = tok:sub(1, 1) == "-"
  local ip, rest = tok:match("^%-?(%d+)(.*)$")
  local frac = rest:match("^%.(%d+)")
  local ex = rest:match("[eE]([+-]?%d+)$")
  -- the significand as a digit string, and the decimal exponent it carries
  local sig, exp10 = ip:sub(1, 1), 0
  if ip ~= "0" then
    for i = 2, #ip do
      local cand = sig .. ip:sub(i, i)
      if above_u64(cand) then
        exp10 = #ip - i + 1   -- this digit and the ones after it
        break
      end
      sig = cand
    end
  end
  if frac then
    for i = 1, #frac do
      local d = frac:sub(i, i)
      local cand = sig == "0" and d or (sig .. d)
      if above_u64(cand) then break end
      sig = cand
      exp10 = exp10 - 1
    end
  end
  if ex then
    local positive_exp = ex:sub(1, 1) ~= "-"
    local digits = ex:gsub("^[+-]", "")
    local e = 0
    for i = 1, #digits do
      local n = e * 10 + (digits:byte(i) - 48)
      if n > 2147483647 then
        if sig ~= "0" and positive_exp then return neg and -math.huge or math.huge end
        return neg and -0.0 or 0.0
      end
      e = n
    end
    exp10 = math.max(-2147483648, math.min(2147483647, positive_exp and exp10 + e or exp10 - e))
  end
  local f = tonumber(sig)
  while true do
    local ae = math.abs(exp10)
    if ae <= 308 then
      if exp10 >= 0 then
        f = f * POW10[ae]
        if f == math.huge then return neg and -math.huge or math.huge end
      else
        f = f / POW10[ae]
      end
      break
    end
    if f == 0 then break end
    if exp10 >= 0 then return neg and -math.huge or math.huge end
    f = f / 1e308
    exp10 = exp10 + 308
  end
  return neg and -f or f
end

local function fmt_token(tok)
  if not tok:find("[.eE]") then
    if tok:sub(1, 1) == "-" then
      local digits = tok:sub(2)
      if digits ~= "0" and (#digits < 19 or (#digits == 19 and not key_less(I64_MIN, digits))) then
        return tok
      end
    elseif #tok < 20 or (#tok == 20 and not key_less(U64_MAX, tok)) then
      return tok
    end
  end
  local x = token_value(tok)
  if x == 0 then return tok:sub(1, 1) == "-" and "-0.0" or "0.0" end
  return fmt_float(x)
end

local function indent(level)
  return string.rep("  ", level)
end

local emit

local function emit_entries(out, ent, level)
  out[#out + 1] = "{\n"
  local pad = indent(level + 1)
  for i, e in ipairs(ent) do
    if i > 1 then out[#out + 1] = ",\n" end
    out[#out + 1] = pad .. enc_string(e[1]) .. ": "
    emit(out, e[2], level + 1, e[3])
  end
  out[#out + 1] = "\n" .. indent(level) .. "}"
end

local function emit_array(out, arr, level)
  local n = #arr
  if n == 0 then
    out[#out + 1] = "[]"
    return
  end
  out[#out + 1] = "[\n"
  local pad = indent(level + 1)
  for i = 1, n do
    if i > 1 then out[#out + 1] = ",\n" end
    out[#out + 1] = pad
    emit(out, arr[i], level + 1)
  end
  out[#out + 1] = "\n" .. indent(level) .. "]"
end

-- The entries of a plain object, keys sorted bytewise.
local function sorted_entries(v)
  local ent = {}
  for k, val in pairs(v) do
    if type(k) ~= "string" then error("ipynb: object key " .. tostring(k) .. " is not a string") end
    ent[#ent + 1] = { k, val }
  end
  table.sort(ent, function(a, b) return key_less(a[1], b[1]) end)
  return ent
end

-- `as_object` is for the known object fields: an empty one is {}, never [].
-- A plain empty table is an array (the way Lua and the RPC layer see it), a
-- decoded or vim.empty_dict() one is an object.
emit = function(out, v, level, as_object)
  local t = type(v)
  if v == nil or v == NULL then
    out[#out + 1] = "null"
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    out[#out + 1] = fmt_number(v)
  elseif t == "string" then
    out[#out + 1] = enc_string(v)
  elseif t == "table" then
    local tok = rawget(v, NUMBER)
    if tok then
      out[#out + 1] = fmt_token(tok)
      return
    end
    local ent = rawget(v, ENTRIES)
    if ent then
      if #ent == 0 then out[#out + 1] = "{}" else emit_entries(out, ent, level) end
    elseif next(v) == nil then
      local mt = getmetatable(v)
      out[#out + 1] = (mt ~= FILE_ARRAY_MT and (as_object or mt == EMPTY_MT)) and "{}" or "[]"
    elseif getmetatable(v) ~= EMPTY_MT and vim.islist(v) then
      emit_array(out, v, level)
    else
      emit_entries(out, sorted_entries(v), level)
    end
  else
    error("ipynb: cannot encode a " .. t)
  end
end

-- The source as nbformat stores it: every line ends with its newline except
-- the last, and an empty source is no lines.
local function source_lines(src)
  local lines = {}
  local pos, n = 1, #src
  while pos <= n do
    local j = src:find("\n", pos, true)
    if j then
      lines[#lines + 1] = src:sub(pos, j)
      pos = j + 1
    else
      lines[#lines + 1] = src:sub(pos)
      break
    end
  end
  return lines
end

-- ---------- reading a file (the file's form) ----------

local MAX_DEPTH = 127   -- serde_json's recursion limit: 128 nested containers fail

-- The position after the UTF-8 sequence that starts at i (a byte of 0x80 or
-- more), or nil when it is not valid. What Rust's std accepts: no overlong
-- forms, no surrogates, nothing above U+10FFFF.
local function utf8_next(s, i)
  local byte = string.byte
  local b = byte(s, i)
  if b < 0xC2 then return nil end
  if b < 0xE0 then
    local b2 = byte(s, i + 1)
    if not b2 or b2 < 0x80 or b2 > 0xBF then return nil end
    return i + 2
  elseif b < 0xF0 then
    local b2, b3 = byte(s, i + 1, i + 2)
    if not b3 or b3 < 0x80 or b3 > 0xBF then return nil end
    local lo, hi = 0x80, 0xBF
    if b == 0xE0 then lo = 0xA0 elseif b == 0xED then hi = 0x9F end
    if b2 < lo or b2 > hi then return nil end
    return i + 3
  elseif b < 0xF5 then
    local b2, b3, b4 = byte(s, i + 1, i + 3)
    if not b4 or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return nil end
    local lo, hi = 0x80, 0xBF
    if b == 0xF0 then lo = 0x90 elseif b == 0xF4 then hi = 0x8F end
    if b2 < lo or b2 > hi then return nil end
    return i + 4
  end
  return nil
end

local char = string.char

-- The UTF-8 bytes of a code point that is not a surrogate.
local function utf8_char(cp)
  if cp < 0x80 then return char(cp) end
  if cp < 0x800 then return char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40) end
  if cp < 0x10000 then
    return char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  return char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
    0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local SIMPLE_ESCAPE = {
  [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r", [116] = "\t",
}

-- The tree of a JSON text, as serde_json reads it, or nil and the reason.
-- Objects are { [ENTRIES] = { { key, value }, ... } } in the file's order (a
-- repeated key keeps its first position and takes the last value, as
-- serde_json's map does), arrays are plain lists, strings are Lua strings,
-- numbers are { [NUMBER] = token }, true and false are booleans, null is
-- vim.NIL. It accepts exactly the texts serde_json accepts: its grammar
-- (JSON whitespace only, no trailing comma, no leading zero), its nesting
-- limit, valid UTF-8, no raw control character in a string, every escape,
-- surrogate pairs and no lone surrogate, and no number outside the f64 range.
function M.read_tree(text)
  if type(text) ~= "string" then return nil, "not a string" end
  local find, byte, sub, concat = string.find, string.byte, string.sub, table.concat
  local len = #text
  local pos = 1

  local function fail(msg)
    error(("%s at byte %d"):format(msg, pos), 0)
  end

  local function skip_ws()
    pos = find(text, "[^ \t\n\r]", pos) or len + 1
  end

  -- The 4 hex digits after "\u" at position p (the "\"), as a number.
  local function hex4(p)
    local h = sub(text, p + 2, p + 5)
    if not h:find("^%x%x%x%x$") then pos = p; fail("invalid \\u escape") end
    return tonumber(h, 16)
  end

  -- The next byte at or after i that ends a plain run of a string: a quote,
  -- a backslash, a control byte, or a byte of a UTF-8 sequence (checked here,
  -- then skipped). Nil when the text ends.
  local STOP = '[%z\1-\31"\\\128-\255]'
  local function next_stop(i)
    local p = find(text, STOP, i)
    while p and byte(text, p) >= 128 do
      local nx = utf8_next(text, p)
      if not nx then pos = p; fail("invalid UTF-8") end
      p = find(text, STOP, nx)
    end
    return p
  end

  local function parse_string()
    local start = pos + 1
    local p = next_stop(start)
    if not p then pos = len + 1; fail("unterminated string") end
    if byte(text, p) == 34 then
      pos = p + 1
      return sub(text, start, p - 1)
    end
    local parts, n = {}, 0
    local cur = start
    while true do
      if p > cur then n = n + 1; parts[n] = sub(text, cur, p - 1) end
      local c = byte(text, p)
      if c == 34 then
        pos = p + 1
        return concat(parts)
      elseif c == 92 then
        local e = byte(text, p + 1)
        local simple = e and SIMPLE_ESCAPE[e]
        if simple then
          n = n + 1; parts[n] = simple
          cur = p + 2
        elseif e == 117 then
          local cp = hex4(p)
          cur = p + 6
          if cp >= 0xD800 and cp <= 0xDBFF then
            if sub(text, p + 6, p + 7) ~= "\\u" then pos = p; fail("lone surrogate") end
            local lo = hex4(p + 6)
            if lo < 0xDC00 or lo > 0xDFFF then pos = p; fail("lone surrogate") end
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
            cur = p + 12
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            pos = p; fail("lone surrogate")
          end
          n = n + 1; parts[n] = utf8_char(cp)
        else
          pos = p; fail("invalid escape")
        end
      else
        pos = p; fail("control character in string")
      end
      p = next_stop(cur)
      if not p then pos = len + 1; fail("unterminated string") end
    end
  end

  local function parse_number()
    local _, e = find(text, "^-?0", pos)
    if not e then _, e = find(text, "^-?[1-9]%d*", pos) end
    if not e then fail("invalid number") end
    local _, fe = find(text, "^%.%d+", e + 1)
    if fe then e = fe end
    local _, xe = find(text, "^[eE][+-]?%d+", e + 1)
    if xe then e = xe end
    local tok = sub(text, pos, e)
    local x = token_value(tok)
    if x == math.huge or x == -math.huge then fail("number out of range") end
    pos = e + 1
    return { [NUMBER] = tok }
  end

  local parse_value

  local function parse_object(depth)
    if depth > MAX_DEPTH then fail("recursion limit exceeded") end
    pos = pos + 1
    local ent, seen, n = {}, {}, 0
    skip_ws()
    if byte(text, pos) == 125 then
      pos = pos + 1
      return { [ENTRIES] = ent }
    end
    while true do
      skip_ws()
      if byte(text, pos) ~= 34 then fail("expected a string key") end
      local key = parse_string()
      skip_ws()
      if byte(text, pos) ~= 58 then fail("expected ':'") end
      pos = pos + 1
      skip_ws()
      local val = parse_value(depth)
      local e = seen[key]
      if e then
        e[2] = val
      else
        e = { key, val }
        n = n + 1
        ent[n] = e
        seen[key] = e
      end
      skip_ws()
      local c = byte(text, pos)
      if c == 44 then
        pos = pos + 1
      elseif c == 125 then
        pos = pos + 1
        return { [ENTRIES] = ent }
      else
        fail("expected ',' or '}'")
      end
    end
  end

  local function parse_array(depth)
    if depth > MAX_DEPTH then fail("recursion limit exceeded") end
    pos = pos + 1
    local arr, n = {}, 0
    skip_ws()
    if byte(text, pos) == 93 then
      pos = pos + 1
      return setmetatable(arr, FILE_ARRAY_MT)
    end
    while true do
      skip_ws()
      n = n + 1
      arr[n] = parse_value(depth)
      skip_ws()
      local c = byte(text, pos)
      if c == 44 then
        pos = pos + 1
      elseif c == 93 then
        pos = pos + 1
        return arr
      else
        fail("expected ',' or ']'")
      end
    end
  end

  -- depth is the number of containers around the value.
  parse_value = function(depth)
    local c = byte(text, pos)
    if c == 34 then return parse_string() end
    if c == 123 then return parse_object(depth + 1) end
    if c == 91 then return parse_array(depth + 1) end
    if c == 45 or (c and c >= 48 and c <= 57) then return parse_number() end
    if c == 116 and sub(text, pos, pos + 3) == "true" then pos = pos + 4; return true end
    if c == 102 and sub(text, pos, pos + 4) == "false" then pos = pos + 5; return false end
    if c == 110 and sub(text, pos, pos + 3) == "null" then pos = pos + 4; return NULL end
    fail(c and "expected a value" or "unexpected end of text")
  end

  local ok, res = pcall(function()
    skip_ws()
    local v = parse_value(0)
    skip_ws()
    if pos <= len then fail("trailing characters") end
    return v
  end)
  if not ok then return nil, tostring(res) end
  return res
end

-- ---------- keeping the file's form ----------

local PLAIN, DATA, B64 = 1, 2, 3

local function is_file_object(f)
  return type(f) == "table" and rawget(f, ENTRIES) ~= nil
end

local function is_file_number(f)
  return type(f) == "table" and rawget(f, NUMBER) ~= nil
end

local function is_file_array(f)
  return type(f) == "table" and rawget(f, ENTRIES) == nil and rawget(f, NUMBER) == nil
end

-- The value of key k in a file object, or nil. A value, always: a bare
-- fall-through would return nothing at all, and type(file_get(...)) of a
-- missing key (a cell without an id) raises "value expected".
local function file_get(f, k)
  for _, e in ipairs(rawget(f, ENTRIES)) do
    if e[1] == k then return e[2] end
  end
  return nil
end

-- A model object: a table with string keys, or the empty dictionary. A plain
-- empty table is an array, the way the RPC layer sees it.
local function is_model_object(m)
  if getmetatable(m) == EMPTY_MT then return true end
  return next(m) ~= nil and not vim.islist(m)
end

local function is_empty_table(v)
  return next(v) == nil
end

local function is_empty_file_container(f)
  local ent = rawget(f, ENTRIES)
  if ent then return #ent == 0 end
  return next(f) == nil
end

local BLANK = "[ \t\n\v\f\r]"

local function strip_blanks(s)
  if s:find(BLANK) then return (s:gsub(BLANK, "")) end
  return s
end

-- The text of a string or of a list of strings joined, else nil. A model
-- table is a list of strings only when it is not an object.
local function b64_text(v, file)
  if type(v) == "string" then return v end
  if type(v) ~= "table" then return nil end
  if file then
    if rawget(v, ENTRIES) or rawget(v, NUMBER) then return nil end
  else
    if getmetatable(v) == EMPTY_MT then return nil end
    if next(v) ~= nil and not vim.islist(v) then return nil end
  end
  for i = 1, #v do
    if type(v[i]) ~= "string" then return nil end
  end
  return table.concat(v)
end

-- Whether two image values are the same data: nil unless each is a string or
-- a list of strings; true when they are the same text with the blanks removed.
-- An image that ends in a newline in the file (one is the other plus trailing
-- blanks) is decided without a pass over the text.
local function b64_same(m, f)
  local a = b64_text(m, false)
  if a == nil then return nil end
  local b = b64_text(f, true)
  if b == nil then return nil end
  if a == b then return true end
  local short, long = a, b
  if #a > #b then short, long = b, a end
  if #short < #long and long:sub(1, #short) == short and not long:find("[^ \t\n\v\f\r]", #short + 1) then
    return true
  end
  return strip_blanks(a) == strip_blanks(b)
end

-- The context of the child k of an object in ctx; `f_entries` are the file
-- object's entries, which say whether it has a string output_type.
local function child_ctx(ctx, f_entries, k)
  if ctx == PLAIN and k == "data" then
    for _, e in ipairs(f_entries) do
      if e[1] == "output_type" then
        return type(e[2]) == "string" and DATA or PLAIN
      end
    end
    return PLAIN
  end
  if ctx == DATA and M.B64_IMAGE[k] then return B64 end
  return PLAIN
end

local merge

-- Two objects: the file's keys in the file's order, each merged with the
-- editor's value (a key the editor lacks is dropped); then the editor's other
-- keys sorted. Returns the file object itself when nothing differs.
local function merge_object(m, f, ctx)
  local f_entries = rawget(f, ENTRIES)
  local out, n = {}, 0
  local all, used = true, 0
  for i = 1, #f_entries do
    local fe = f_entries[i]
    local k = fe[1]
    local mv = m[k]
    if mv ~= nil then
      used = used + 1
      local v, same = merge(mv, fe[2], child_ctx(ctx, f_entries, k))
      if same then
        n = n + 1; out[n] = fe
      else
        all = false
        n = n + 1; out[n] = { k, v }
      end
    else
      all = false
    end
  end
  local total = 0
  for _ in pairs(m) do total = total + 1 end
  if total > used then
    all = false
    local fset = {}
    for i = 1, #f_entries do fset[f_entries[i][1]] = true end
    local extra = {}
    for k, v in pairs(m) do
      if type(k) ~= "string" then error("ipynb: object key " .. tostring(k) .. " is not a string") end
      if not fset[k] then extra[#extra + 1] = { k, v } end
    end
    table.sort(extra, function(a, b) return key_less(a[1], b[1]) end)
    for _, e in ipairs(extra) do n = n + 1; out[n] = e end
  end
  if all then return f, true end
  return { [ENTRIES] = out }, false
end

-- Two arrays of the same length, element by element (each in the Plain
-- context).
local function merge_array(m, f)
  local out, all = {}, true
  for i = 1, #f do
    local v, same = merge(m[i], f[i], PLAIN)
    out[i] = v
    if not same then all = false end
  end
  if all then return f, true end
  return out, false
end

-- The editor's value m against the file's value f at the same place (the
-- rules of core/src/notebook/fileform.rs). Returns the value to write and whether it
-- is the file's value in full.
merge = function(m, f, ctx)
  if ctx == B64 then
    local same = b64_same(m, f)
    if same ~= nil then
      if same then return f, true end
      return m, false
    end
  end
  local tf = type(f)
  if tf == "table" then
    local tok = rawget(f, NUMBER)
    if tok then
      if type(m) == "number" and token_value(tok) == m then return f, true end
      return m, false
    end
    if type(m) ~= "table" then return m, false end
    if is_empty_table(m) and is_empty_file_container(f) then return f, true end
    if rawget(f, ENTRIES) then
      if is_model_object(m) then return merge_object(m, f, ctx) end
      return m, false
    end
    if next(m) ~= nil and not is_model_object(m) and #m == #f then
      return merge_array(m, f)
    end
    return m, false
  end
  if m == f then return f, true end
  return m, false
end

-- ---------- cells ----------

-- Output keys the backend never writes: the editor's private `_` keys and
-- the in-memory display id. data and metadata are always objects.
local function output_value(o)
  local ent = {}
  for k, v in pairs(o) do
    if type(k) == "string" and k:sub(1, 1) ~= "_" and k ~= "transient" then
      ent[#ent + 1] = { k, v, k == "data" or k == "metadata" }
    end
  end
  table.sort(ent, function(a, b) return key_less(a[1], b[1]) end)
  return { [ENTRIES] = ent }
end

-- The editor's output as a table that merge can compare: without the private
-- and in-memory keys, data and metadata objects even when empty.
local function output_copy(o)
  local copy = {}
  for k, v in pairs(o) do
    if type(k) == "string" and k:sub(1, 1) ~= "_" and k ~= "transient" then copy[k] = v end
  end
  for _, k in ipairs({ "data", "metadata" }) do
    if type(copy[k]) == "table" and next(copy[k]) == nil then copy[k] = vim.empty_dict() end
  end
  return copy
end

-- The outputs of a cell: the file's form for each output that is the file's
-- output at the same position (the same count; the editor's canonical output
-- for a count that differs and for a file output that is not an object).
local function outputs_value(outs, fouts)
  local list = {}
  if fouts == nil or not is_file_array(fouts) or #fouts ~= #outs then
    for i, o in ipairs(outs) do list[i] = output_value(o) end
    return list
  end
  for i, o in ipairs(outs) do
    if is_file_object(fouts[i]) then
      local copy = output_copy(o)
      if next(copy) == nil then copy = vim.empty_dict() end
      list[i] = (merge(copy, fouts[i], PLAIN))
    else
      list[i] = output_value(o)
    end
  end
  return list
end

-- The cell fields the backend names, in its order, then the extra fields
-- sorted. The reserved names are never extra (from_model drops them).
local RESERVED = { cell_type = true, id = true, source = true, execution_count = true, outputs = true, metadata = true }

-- The entries of the extra fields: with a paired file cell, the file's other
-- keys merged with the editor's (the file's order); else sorted.
local function extra_entries(extra, fc)
  local mx = {}
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      if type(k) == "string" and not RESERVED[k] then mx[k] = v end
    end
  end
  if fc then
    local fent = {}
    for _, e in ipairs(rawget(fc, ENTRIES)) do
      if not RESERVED[e[1]] then fent[#fent + 1] = e end
    end
    local merged = merge(mx, { [ENTRIES] = fent }, PLAIN)
    local ent = type(merged) == "table" and rawget(merged, ENTRIES)
    if ent then return ent end
    mx = merged
  end
  local list = {}
  for k, v in pairs(mx) do list[#list + 1] = { k, v } end
  table.sort(list, function(a, b) return key_less(a[1], b[1]) end)
  return list
end

-- fc is the file cell this cell pairs with (a file object), or nil.
local function cell_value(c, fc)
  local meta = c.metadata or vim.empty_dict()
  local fmeta = fc and file_get(fc, "metadata")
  if fmeta ~= nil then meta = (merge(meta, fmeta, PLAIN)) end
  local ent = {
    { "cell_type", c.cell_type or "code" },
    { "id", c.id or "" },
    { "metadata", meta, true },
    { "source", source_lines(c.source or "") },
  }
  if (c.cell_type or "code") == "code" then
    local n = c.execution_count
    if type(n) ~= "number" or n < 0 or n ~= math.floor(n) or n >= TWO64 then n = NULL end
    ent[#ent + 1] = { "execution_count", n }
    ent[#ent + 1] = { "outputs", outputs_value(c.outputs or {}, fc and file_get(fc, "outputs")) }
  end
  for _, e in ipairs(extra_entries(c.extra, fc)) do ent[#ent + 1] = e end
  return { [ENTRIES] = ent }
end

-- The place a model cell says it had in the file (file_index, 0-based), or
-- nil. Mirrors file_indexes in core/src/notebook/fileform.rs.
local function file_index_of(c)
  local k = c.file_index
  if type(k) == "number" and k >= 0 and k == math.floor(k) and k < TWO64 then return k end
  return nil
end

-- For each model cell, the file cell it pairs with, or nil. Mirrors pair_cells
-- in core/src/notebook/fileform.rs. A pair never changes a value (the editor's value is
-- written wherever the two differ), so a wrong pair costs only the file's form.
-- A file cell is paired once. The cell types must be equal only for the
-- position rule (a file cell without one is a code cell): an id or a
-- file_index names the cell whatever its type is now, since a type change
-- keeps the cell's metadata and extra fields. In two passes over the cells:
-- 1. A cell pairs with the file cell that has its string id, when that id is
--    held by exactly one file cell (an id several cells hold names none).
-- 2. A cell still unpaired pairs by the place the editor says it had in the
--    file (file_index): the file cell at that index when it is an object and
--    unused. Once any cell carries such an index the others are the editor's
--    own new cells and stay unpaired. A model that carries none (an editor that
--    does not track them) pairs by position instead: the file cell at the
--    cell's own index, when it has no string id, the cell's id names no file
--    cell, it is unused and its type equals the cell's.
local function pair_cells(cells, fcells)
  local by_id = {}   -- id -> the file cell's index, or false when several hold it
  for j = 1, #fcells do
    local fc = fcells[j]
    if is_file_object(fc) then
      local id = file_get(fc, "id")
      if type(id) == "string" then
        if by_id[id] == nil then by_id[id] = j else by_id[id] = false end
      end
    end
  end
  local function compatible(c, j)
    local ft = file_get(fcells[j], "cell_type")
    if ft == nil then ft = "code" end
    return ft == (c.cell_type or "code")
  end
  local used, found = {}, {}
  for i, c in ipairs(cells) do
    local id = c.id
    local j = type(id) == "string" and by_id[id] or nil
    if j and not used[j] then
      used[j] = true
      found[i] = j
    end
  end
  local tracked = false
  for _, c in ipairs(cells) do
    if file_index_of(c) ~= nil then tracked = true; break end
  end
  for i, c in ipairs(cells) do
    if not found[i] then
      local j
      if tracked then
        local k = file_index_of(c)
        j = k ~= nil and k + 1 or nil
        if j and not (j <= #fcells and is_file_object(fcells[j])) then j = nil end
      else
        local fc = fcells[i]
        if is_file_object(fc) and type(file_get(fc, "id")) ~= "string"
            and not (type(c.id) == "string" and by_id[c.id] ~= nil) and compatible(c, i) then
          j = i
        end
      end
      if j and not used[j] then
        used[j] = true
        found[i] = j
      end
    end
  end
  local pairs_ = {}
  for i, j in pairs(found) do pairs_[i] = fcells[j] end
  return pairs_
end

-- ---------- stand-ins (F36) ----------

local SHOWS = { display_data = true, execute_result = true }

-- The text of a file node that is a string or a list of strings, else nil.
local function node_text(v)
  if type(v) == "string" then return v end
  if type(v) == "table" and rawget(v, ENTRIES) == nil and rawget(v, NUMBER) == nil then
    for i = 1, #v do
      if type(v[i]) ~= "string" then return nil end
    end
    return table.concat(v)
  end
  return nil
end

-- The member `mime` of the file output at `index` (1-based) of the file cell
-- fc, when that output shows images and the member's text has `sum`.
local function member_in_cell(fc, index, mime, sum)
  local outs = is_file_object(fc) and file_get(fc, "outputs")
  if not (outs and is_file_array(outs)) then return nil end
  local o = outs[index]
  if not is_file_object(o) or not SHOWS[file_get(o, "output_type")] then return nil end
  local data = file_get(o, "data")
  local v = is_file_object(data) and file_get(data, mime)
  local t = v ~= nil and node_text(v)
  if t and require("jupynvim.notebook.xxh3").text_sum(t) == sum then return v end
  return nil
end

-- The first member `mime` of the file, in file order, in an output that shows
-- images, whose text has `sum`.
local function member_by_sum(fcells, mime, sum)
  for _, fc in ipairs(fcells) do
    local outs = is_file_object(fc) and file_get(fc, "outputs")
    if outs and is_file_array(outs) then
      for k = 1, #outs do
        local v = member_in_cell(fc, k, mime, sum)
        if v ~= nil then return v end
      end
    end
  end
  return nil
end

-- The model with every stand-in (an image member the open sent as its box,
-- which the editor never fetched) given its member, the rule of the
-- backend's restore (core/src/notebook/fileform.rs resolve_stand_ins): its
-- inline, else the file's member at the place its jnv_ref names (the file
-- cell with that id, else the one the model cell of that id pairs with) when
-- its text has the stand-in's sum, else the file's first member of that type
-- with that sum (the tree's node: its form is kept), else none: the member is
-- left out, and its place { cell_id, index, mime } is listed. The editor's
-- tables are never changed: a resolved output and its data are new tables.
-- Returns the cells to write and the places left out.
local function resolve_stand_ins(mcells, fcells)
  local unresolved = {}
  local any = false
  for _, c in ipairs(mcells) do
    for _, o in ipairs(c.outputs or {}) do
      if type(o) == "table" and type(o.data) == "table" then
        for _, v in pairs(o.data) do
          if type(v) == "table" and type(v.jnv_ref) == "table" then any = true; break end
        end
      end
      if any then break end
    end
    if any then break end
  end
  if not any then return mcells, unresolved end
  fcells = fcells or {}
  local by_id = {}
  for j = 1, #fcells do
    local id = is_file_object(fcells[j]) and file_get(fcells[j], "id")
    if type(id) == "string" then
      if by_id[id] == nil then by_id[id] = j else by_id[id] = false end
    end
  end
  local paired = {}
  for i, fc in pairs(pair_cells(mcells, fcells)) do
    local c = mcells[i]
    if type(c.id) == "string" then paired[c.id] = fc end
  end
  local out = {}
  for i, c in ipairs(mcells) do
    local outs, changed = {}, false
    for j, o in ipairs(c.outputs or {}) do
      local data = type(o) == "table" and o.data
      local copy
      if type(data) == "table" then
        for mime, v in pairs(data) do
          if type(v) == "table" and type(v.jnv_ref) == "table" then
            copy = copy or vim.deepcopy(data, true)
            local val
            if type(v.inline) == "string" or type(v.inline) == "table" then
              val = v.inline
            else
              local r, sum = v.jnv_ref, v.sum
              local fc
              if type(r.cell_id) == "string" then
                local j0 = by_id[r.cell_id]
                fc = j0 and fcells[j0] or paired[r.cell_id]
              end
              val = fc and member_in_cell(fc, tonumber(r.index) or 0, r.mime or mime, sum)
              if val == nil then val = member_by_sum(fcells, mime, sum) end
            end
            if val == nil then
              unresolved[#unresolved + 1] = { cell_id = c.id, index = j, mime = mime }
            end
            copy[mime] = val
          end
        end
      end
      if copy then
        local o2 = {}
        for k, x in pairs(o) do o2[k] = x end
        o2.data = copy
        outs[j], changed = o2, true
      else
        outs[j] = o
      end
    end
    if changed then
      local c2 = {}
      for k, x in pairs(c) do c2[k] = x end
      c2.outputs = outs
      out[i] = c2
    else
      out[i] = c
    end
  end
  return out, unresolved
end
M._resolve_stand_ins = resolve_stand_ins

-- The notebook as the backend writes it: cells, metadata, nbformat and
-- nbformat_minor, then one newline. model is what Notebook:to_model returns.
-- tree, when given, is M.read_tree of the file this replaces: every value
-- that is the same content as the file's value at the same place keeps the
-- file's form. A tree that is not an object is ignored. Returns the text and
-- the places of the image members left out (stand-ins the tree no longer
-- holds; resolve_stand_ins), an empty list when none.
function M.encode(model, tree)
  local fcells, fmeta
  if is_file_object(tree) then
    local c = file_get(tree, "cells")
    if is_file_array(c) then fcells = c end
    fmeta = file_get(tree, "metadata")
  end
  local mcells = model.cells or {}
  -- the stand-ins get their members from the tree (with no tree only an inline one)
  local unresolved
  mcells, unresolved = resolve_stand_ins(mcells, fcells)
  if #mcells == 0 then
    -- restore_session gives an empty notebook one new code cell, and pairs it
    -- as it pairs any cell that has no file_index
    mcells = { { id = M.fresh_id(), cell_type = "code", source = "", outputs = {} } }
  end
  local paired = fcells and pair_cells(mcells, fcells) or {}
  local cells = {}
  for i, c in ipairs(mcells) do cells[i] = cell_value(c, paired[i]) end
  local meta = model.metadata or vim.empty_dict()
  if fmeta ~= nil then meta = (merge(meta, fmeta, PLAIN)) end
  local root = { [ENTRIES] = {
    { "cells", cells },
    { "metadata", meta, true },
    { "nbformat", model.nbformat or 4 },
    { "nbformat_minor", model.nbformat_minor or 5 },
  } }
  local out = {}
  emit(out, root, 0)
  out[#out + 1] = "\n"
  return table.concat(out), unresolved
end

-- The writer's bytes for a tree alone (tests): what the backend writes for
-- the same file.
function M._emit_tree(node)
  local out = {}
  emit(out, node, 0)
  out[#out + 1] = "\n"
  return table.concat(out)
end

-- Neovim's msgpack encoder (0.11.5 and 0.12.5; its decoder is right) writes
-- some numbers as other numbers: negative integers below -2^32 (-4294967297
-- goes out as -1), integers below -2^63 (-(2^63 + 2048) as -2048), 2^64 (as
-- 2^64 - 1), and on 0.11.5 also -129 and -32769. The backend puts each one
-- back from the text int_patches gives (apply_int_patches in notebook.rs).
-- Which numbers are wrong is found by encoding each candidate and reading the
-- result back, so a Neovim that fixes the encoder sends no patches.
local function mpack_wrong(x)
  local e = vim.mpack.encode(x)
  if vim.mpack.decode(e) ~= x then return true end
  -- Outside the 64-bit integer range the number must go out as a float.
  if x < -TWO63 or x >= TWO64 then
    local b = e:byte(1)
    return b ~= 0xcb and b ~= 0xca
  end
  return false
end

-- The patches for the numbers of a model (its metadata and its cells) that
-- the encoder gets wrong: a list of { path, text }, path being the steps from
-- the model's root (0-based list positions, string keys), text the number in
-- decimal. Nil when there are none, so a normal restore carries no patches.
-- Only integral numbers below -32 or at least 2^64 are candidates; the
-- non-negative integers below 2^64 came out right in boundary and random
-- samples on both versions, and a test keeps watching some of them.
function M.int_patches(model)
  local out
  local path = {}
  local function walk(v)
    local t = type(v)
    if t == "number" then
      if v == math.floor(v) and (v < -32 or v >= TWO64) and mpack_wrong(v) then
        out = out or {}
        local p = {}
        for i, s in ipairs(path) do p[i] = s end
        out[#out + 1] = { p, string.format("%.0f", v) }
      end
    elseif t == "table" then
      local list = vim.islist(v)
      for k, x in pairs(v) do
        path[#path + 1] = list and (k - 1) or k
        walk(x)
        path[#path] = nil
      end
    end
  end
  path = { "metadata" }
  walk(model.metadata)
  path = { "cells" }
  walk(model.cells)
  return out
end

-- 8 lowercase hex characters, the form new cell ids take in the backend. They
-- come from the system's random source: Lua's global generator belongs to the
-- user's config and the other plugins, and is neither seeded nor drawn from.
local fallback_seq = 0
function M.fresh_id()
  local b = vim.uv.random(4)
  if type(b) == "string" and #b >= 4 then
    return ("%02x%02x%02x%02x"):format(b:byte(1, 4))
  end
  -- no entropy source (not seen on a real system): the clock and a count
  -- still give ids that differ
  fallback_seq = fallback_seq + 1
  return ("%08x"):format((vim.uv.hrtime() + fallback_seq * 2654435761) % 4294967296)
end

-- Gives every cell whose id is empty, starts with "new_" or repeats an
-- earlier cell's id a fresh id, as restore_session does, so the file the
-- writer produces has the ids the backend would write.
function M.assign_fresh_ids(nb)
  local used, fresh = {}, {}
  for i, c in ipairs(nb.cells) do
    local id = c.id
    if type(id) ~= "string" or id == "" or id:sub(1, 4) == "new_" or used[id] then
      fresh[#fresh + 1] = i
    else
      used[id] = true
    end
  end
  for _, i in ipairs(fresh) do
    local c = nb.cells[i]
    local old = c.id
    local new
    repeat new = M.fresh_id() until not used[new]
    used[new] = true
    c.id = new
    -- The timing bar follows the cell when no other cell still has the old id.
    if type(old) == "string" and not used[old] and nb.cell_state and nb.cell_state[old] then
      nb.cell_state[new] = nb.cell_state[old]
      nb.cell_state[old] = nil
    end
  end
  return nb
end

-- Writes all of text at the file position fd is at. Returns true, or nil and
-- the error.
local function write_all(fd, text)
  local written = 0
  while written < #text do
    local chunk = written == 0 and text or text:sub(written + 1)
    local n, err = vim.uv.fs_write(fd, chunk, -1)
    if not n then return nil, err end
    written = written + n
  end
  return true
end

-- Whether a rename over the existing file `st` describes would not give the
-- same file back: another name for it (a hard link) would keep the old
-- contents, another owner would lose the file to the user, and a folder the
-- user cannot write to has no room for the temporary file. Only a regular
-- file is written in place: opening a pipe for writing waits for a reader.
local function needs_in_place(path, st)
  return st.type == "file" and (st.nlink > 1 or st.uid ~= vim.uv.getuid()
    or not vim.uv.fs_access(vim.fs.dirname(path), "W"))
end

-- Writes text over the existing file itself, as the backend writes it (the
-- file is truncated, then written and flushed): its inode, owner, mode and
-- every name it has stay.
local function write_in_place(path, text)
  local fd, oerr = vim.uv.fs_open(path, "w", 420)
  if not fd then return nil, oerr end
  local ok, err = write_all(fd, text)
  if ok then ok, err = vim.uv.fs_fsync(fd) end
  local cok, cerr = vim.uv.fs_close(fd)
  if not ok then return nil, err end
  if not cok then return nil, cerr end
  return true
end

-- Writes text to path atomically: a temporary file in the same directory is
-- written, flushed and renamed over path. The file keeps its mode; a new one
-- gets `new_mode` (the umask applies) or, when none is given, the mode a plain
-- write would. Returns true, or nil and the error. The temporary file is
-- removed on every failure. A file a rename would not keep as it is (a hard
-- link, another owner's, one in a folder that cannot be written to) is
-- written in place instead, as the backend writes it.
function M.write_file(path, text, new_mode)
  local st = vim.uv.fs_stat(path)
  if st and needs_in_place(path, st) then return write_in_place(path, text) end
  local mode = st and (st.mode % 4096) or new_mode or 420
  local tmp = vim.fs.dirname(path) .. "/." .. vim.fs.basename(path) .. "." .. M.fresh_id() .. ".tmp"
  local fd, oerr = vim.uv.fs_open(tmp, "wx", mode)
  if not fd then return nil, oerr end
  local open = true
  local function fail(err)
    if open then vim.uv.fs_close(fd) end
    vim.uv.fs_unlink(tmp)
    return nil, err
  end
  local wok, werr = write_all(fd, text)
  if not wok then return fail(werr) end
  local sok, serr = vim.uv.fs_fsync(fd)
  if not sok then return fail(serr) end
  open = false
  local cok, cerr = vim.uv.fs_close(fd)
  if not cok then return fail(cerr) end
  if st then
    local chok, cherr = vim.uv.fs_chmod(tmp, mode)
    if not chok then return fail(cherr) end
  end
  local rok, rerr = vim.uv.fs_rename(tmp, path)
  if not rok then return fail(rerr) end
  return true
end

return M
