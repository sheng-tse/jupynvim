-- The sum a stand-in names its image member by (core/src/notebook/lazy.rs
-- text_sum), in plain Lua: XXH3-64 with the default secret and seed 0 over the
-- text's length (u64, little endian), its first 4096 and its last 4096 bytes
-- (they overlap for a text under 8192 bytes, and are then fed twice), as 16
-- lower-case hex digits. Lengths are bytes. The editor's writer resolves a
-- stand-in with it when no backend answers (notebook/ipynb.lua), so it runs on
-- LuaJIT and on a Neovim built without it: 64-bit values are two 32-bit halves
-- held in Lua numbers (each product is split so a double holds it exactly),
-- with `bit` for the xors when it is there and arithmetic when it is not. No
-- ffi. tests/spec/restart/stand_in_spec.lua S1 holds it to the backend's sums.
local M = {}

local floor = math.floor
local byte, sub, fmt = string.byte, string.sub, string.format
local TWO32, TWO16 = 4294967296, 65536

local okb, bitlib = pcall(require, "bit")
local bxor32
if okb and type(bitlib) == "table" and type(bitlib.bxor) == "function" then
  local bxor = bitlib.bxor
  bxor32 = function(a, b) return bxor(a, b) % TWO32 end
else
  -- xor of two 32-bit numbers, a nibble at a time
  local X = {}
  for i = 0, 15 do
    X[i] = {}
    for j = 0, 15 do
      local r, a, b, p = 0, i, j, 1
      for _ = 1, 4 do
        if a % 2 ~= b % 2 then r = r + p end
        a, b, p = floor(a / 2), floor(b / 2), p * 2
      end
      X[i][j] = r
    end
  end
  bxor32 = function(a, b)
    local r, p = 0, 1
    for _ = 1, 8 do
      r = r + X[a % 16][b % 16] * p
      a, b, p = floor(a / 16), floor(b / 16), p * 16
    end
    return r
  end
end
M._has_bit = okb and type(bitlib) == "table" or false

-- 32 x 32 -> 64 bits, as (hi, lo)
local function mul32(a, b)
  local a1, a0 = floor(a / TWO16), a % TWO16
  local b1, b0 = floor(b / TWO16), b % TWO16
  local mid = a1 * b0 + a0 * b1
  local lo = a0 * b0 + (mid % TWO16) * TWO16
  local carry = floor(lo / TWO32)
  return (a1 * b1 + floor(mid / TWO16) + carry) % TWO32, lo % TWO32
end

-- the low 32 bits of a 32 x 32 product
local function mullo32(a, b)
  local a1, a0 = floor(a / TWO16), a % TWO16
  local b1, b0 = floor(b / TWO16), b % TWO16
  return (((a1 * b0 + a0 * b1) % TWO16) * TWO16 + a0 * b0) % TWO32
end

-- 64 x 64 -> the low 64 bits
local function mul64(ah, al, bh, bl)
  local h, l = mul32(al, bl)
  return (h + mullo32(ah, bl) + mullo32(al, bh)) % TWO32, l
end

-- 64 x 64 -> 128 bits, folded: the low 64 bits xor the high 64 bits
local function mul128_fold(ah, al, bh, bl)
  local p0h, p0l = mul32(al, bl)
  local p1h, p1l = mul32(al, bh)
  local p2h, p2l = mul32(ah, bl)
  local p3h, p3l = mul32(ah, bh)
  local t = p0h + p1l + p2l
  local w1, c1 = t % TWO32, floor(t / TWO32)
  local t2 = p1h + p2h + p3l + c1
  local w2, c2 = t2 % TWO32, floor(t2 / TWO32)
  local w3 = (p3h + c2) % TWO32
  return bxor32(w1, w3), bxor32(p0l, w2)
end

local function add64(ah, al, bh, bl)
  local l = al + bl
  return (ah + bh + floor(l / TWO32)) % TWO32, l % TWO32
end

-- h >> s, 0 < s < 64
local function shr64(h, l, s)
  if s >= 32 then return 0, floor(h / 2 ^ (s - 32)) end
  local p = 2 ^ s
  return floor(h / p), floor(l / p) + (h % p) * 2 ^ (32 - s)
end

-- h << s, 0 < s < 64
local function shl64(h, l, s)
  if s >= 32 then return (l * 2 ^ (s - 32)) % TWO32, 0 end
  local p = 2 ^ s
  return ((h * p) % TWO32) + floor(l / 2 ^ (32 - s)), (l * p) % TWO32
end

local function rotl64(h, l, s)
  local ah, al = shl64(h, l, s)
  local bh, bl = shr64(h, l, 64 - s)
  return ah + bh, al + bl  -- the two shifted halves share no bit
end

-- the little-endian u64 at byte offset `at` (0-based) of s, as (hi, lo)
local function read64(s, at)
  local b1, b2, b3, b4, b5, b6, b7, b8 = byte(s, at + 1, at + 8)
  return b5 + b6 * 256 + b7 * 65536 + b8 * 16777216, b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

local function read32(s, at)
  local b1, b2, b3, b4 = byte(s, at + 1, at + 4)
  return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

local SECRET = string.char(
  0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
  0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
  0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
  0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
  0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
  0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
  0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
  0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
  0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
  0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
  0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
  0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e)
local SECRET_SIZE, SECRET_SIZE_MIN = 192, 136

-- the secret's words at every 8-byte offset, read once: SH[k], SL[k] for offset 8k
local SH, SL = {}, {}
for k = 0, SECRET_SIZE / 8 - 1 do SH[k], SL[k] = read64(SECRET, 8 * k) end

local P64_1H, P64_1L = 0x9E3779B1, 0x85EBCA87
local P64_2H, P64_2L = 0xC2B2AE3D, 0x27D4EB4F
local P64_3H, P64_3L = 0x165667B1, 0x9E3779F9
local P64_4H, P64_4L = 0x85EBCA77, 0xC2B2AE63
local P64_5H, P64_5L = 0x27D4EB2F, 0x165667C5
local P32_1, P32_2, P32_3 = 0x9E3779B1, 0x85EBCA77, 0xC2B2AE3D
local MX1H, MX1L = 0x16566791, 0x9E3779F9
local MX2H, MX2L = 0x9FB21C65, 0x1E98DF25

local function avalanche(h, l)
  local sh, sl = shr64(h, l, 37)
  h, l = bxor32(h, sh), bxor32(l, sl)
  h, l = mul64(h, l, MX1H, MX1L)
  return h, bxor32(l, h)  -- h ^= h >> 32
end

local function strong_avalanche(h, l, len)
  local ah, al = rotl64(h, l, 49)
  local bh, bl = rotl64(h, l, 24)
  h, l = bxor32(h, bxor32(ah, bh)), bxor32(l, bxor32(al, bl))
  h, l = mul64(h, l, MX2H, MX2L)
  local sh, sl = shr64(h, l, 35)
  sh, sl = add64(sh, sl, floor(len / TWO32), len % TWO32)
  h, l = bxor32(h, sh), bxor32(l, sl)
  h, l = mul64(h, l, MX2H, MX2L)
  sh, sl = shr64(h, l, 28)
  return bxor32(h, sh), bxor32(l, sl)
end

-- mix16B with seed 0: input at `at`, the secret at byte offset `so`
local function mix16(s, at, so)
  local ih, il = read64(s, at)
  local jh, jl = read64(s, at + 8)
  local kh, kl = read64(SECRET, so)
  local mh, ml = read64(SECRET, so + 8)
  return mul128_fold(bxor32(ih, kh), bxor32(il, kl), bxor32(jh, mh), bxor32(jl, ml))
end

local function len_4to8(s, n)
  local input1, input2 = read32(s, 0), read32(s, n - 4)
  local fh = bxor32(SH[1], SH[2])
  local fl = bxor32(SL[1], SL[2])
  -- input64 = input2 + (input1 << 32), then ^ flip
  return strong_avalanche(bxor32(input1, fh), bxor32(input2, fl), n)
end

local function len_9to16(s, n)
  local f1h, f1l = bxor32(SH[3], SH[4]), bxor32(SL[3], SL[4])
  local ah, al = read64(SECRET, 40)
  local bh, bl = read64(SECRET, 48)
  local f2h, f2l = bxor32(ah, bh), bxor32(al, bl)
  local loh, lol = read64(s, 0)
  loh, lol = bxor32(loh, f1h), bxor32(lol, f1l)
  local hih, hil = read64(s, n - 8)
  hih, hil = bxor32(hih, f2h), bxor32(hil, f2l)
  -- the byte swap of input_lo
  local b1, b2, b3, b4 = lol % 256, floor(lol / 256) % 256, floor(lol / 65536) % 256, floor(lol / 16777216)
  local b5, b6, b7, b8 = loh % 256, floor(loh / 256) % 256, floor(loh / 65536) % 256, floor(loh / 16777216)
  local swh = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
  local swl = b5 * 16777216 + b6 * 65536 + b7 * 256 + b8
  local h, l = 0, n
  h, l = add64(h, l, swh, swl)
  h, l = add64(h, l, hih, hil)
  local mh, ml = mul128_fold(loh, lol, hih, hil)
  h, l = add64(h, l, mh, ml)
  return avalanche(h, l)
end

local function len_17to128(s, n)
  local h, l = mul64(0, n, P64_1H, P64_1L)
  local function acc(at, so)
    local mh, ml = mix16(s, at, so)
    h, l = add64(h, l, mh, ml)
  end
  if n > 32 then
    if n > 64 then
      if n > 96 then
        acc(48, 96)
        acc(n - 64, 112)
      end
      acc(32, 64)
      acc(n - 48, 80)
    end
    acc(16, 32)
    acc(n - 32, 48)
  end
  acc(0, 0)
  acc(n - 16, 16)
  return avalanche(h, l)
end

local function len_129to240(s, n)
  local h, l = mul64(0, n, P64_1H, P64_1L)
  local rounds = floor(n / 16)
  for i = 0, 7 do
    local mh, ml = mix16(s, 16 * i, 16 * i)
    h, l = add64(h, l, mh, ml)
  end
  h, l = avalanche(h, l)
  for i = 8, rounds - 1 do
    local mh, ml = mix16(s, 16 * i, 16 * (i - 8) + 3)
    h, l = add64(h, l, mh, ml)
  end
  local mh, ml = mix16(s, n - 16, SECRET_SIZE_MIN - 17)
  h, l = add64(h, l, mh, ml)
  return avalanche(h, l)
end

-- one stripe of 64 bytes at `at` of s into the accumulators, the secret's
-- words at offset so + 8 * lane (so a multiple of 8 when `aligned`)
local function stripe(AH, AL, s, at, so, aligned)
  local k0 = so / 8
  for i = 0, 7 do
    local b1, b2, b3, b4, b5, b6, b7, b8 = byte(s, at + 8 * i + 1, at + 8 * i + 8)
    local dl = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    local dh = b5 + b6 * 256 + b7 * 65536 + b8 * 16777216
    local kh, kl
    if aligned then kh, kl = SH[k0 + i], SL[k0 + i] else kh, kl = read64(SECRET, so + 8 * i) end
    local xh, xl = bxor32(dh, kh), bxor32(dl, kl)
    -- acc[i ^ 1] += data; acc[i] += lo32(key) * hi32(key)
    local j = (i % 2 == 0) and i + 2 or i
    local l = AL[j] + dl
    AH[j] = (AH[j] + dh + floor(l / TWO32)) % TWO32
    AL[j] = l % TWO32
    local ph, pl = mul32(xl, xh)
    l = AL[i + 1] + pl
    AH[i + 1] = (AH[i + 1] + ph + floor(l / TWO32)) % TWO32
    AL[i + 1] = l % TWO32
  end
end

local function scramble(AH, AL)
  local k0 = (SECRET_SIZE - 64) / 8
  for i = 1, 8 do
    local h, l = AH[i], AL[i]
    local sh, sl = shr64(h, l, 47)
    h, l = bxor32(h, sh), bxor32(l, sl)
    h, l = bxor32(h, SH[k0 + i - 1]), bxor32(l, SL[k0 + i - 1])
    AH[i], AL[i] = mul64(h, l, 0, P32_1)
  end
end

local function hash_long(s, n)
  local AH = { 0, P64_1H, P64_2H, P64_3H, P64_4H, 0, P64_5H, 0 }
  local AL = { P32_3, P64_1L, P64_2L, P64_3L, P64_4L, P32_2, P64_5L, P32_1 }
  local per_block = (SECRET_SIZE - 64) / 8
  local block_len = 64 * per_block
  local blocks = floor((n - 1) / block_len)
  for b = 0, blocks - 1 do
    for k = 0, per_block - 1 do stripe(AH, AL, s, b * block_len + 64 * k, 8 * k, true) end
    scramble(AH, AL)
  end
  local stripes = floor(((n - 1) - block_len * blocks) / 64)
  for k = 0, stripes - 1 do stripe(AH, AL, s, blocks * block_len + 64 * k, 8 * k, true) end
  stripe(AH, AL, s, n - 64, SECRET_SIZE - 64 - 7, false)
  -- merge the accumulators
  local h, l = mul64(floor(n / TWO32), n % TWO32, P64_1H, P64_1L)
  for i = 0, 3 do
    local kh, kl = read64(SECRET, 11 + 16 * i)
    local mh, ml = read64(SECRET, 11 + 16 * i + 8)
    local fh, fl = mul128_fold(bxor32(AH[2 * i + 1], kh), bxor32(AL[2 * i + 1], kl),
      bxor32(AH[2 * i + 2], mh), bxor32(AL[2 * i + 2], ml))
    h, l = add64(h, l, fh, fl)
  end
  return avalanche(h, l)
end

-- XXH3-64 of s (at least 4 bytes, which every text_sum input is), seed 0, as (hi, lo)
local function xxh3(s)
  local n = #s
  if n < 4 then error("xxh3: an input under 4 bytes is never a text sum's", 2) end
  if n <= 8 then return len_4to8(s, n) end
  if n <= 16 then return len_9to16(s, n) end
  if n <= 128 then return len_17to128(s, n) end
  if n <= 240 then return len_129to240(s, n) end
  return hash_long(s, n)
end

-- The 16 hex digits of xxh3-64 of s (tests).
function M.xxh3_hex(s)
  local h, l = xxh3(s)
  return fmt("%08x%08x", h, l)
end

local EDGE = 4096

-- The sum of a text given as one string or a list of strings (its parts,
-- joined): the stand-in's `sum` of a member whose text it is.
function M.text_sum(parts)
  local text = type(parts) == "table" and table.concat(parts) or parts
  local n = #text
  local e = math.min(n, EDGE)
  local len8 = string.char(n % 256, floor(n / 256) % 256, floor(n / 65536) % 256, floor(n / 16777216) % 256,
    floor(n / TWO32) % 256, floor(n / 2 ^ 40) % 256, floor(n / 2 ^ 48) % 256, 0)
  return M.xxh3_hex(len8 .. sub(text, 1, e) .. sub(text, n - e + 1, n))
end

return M
