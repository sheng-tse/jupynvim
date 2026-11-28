-- The faces SVG text needs that no machine has by default (D24): fetched on first need, once, into the plugin's
-- data folder, and handed to the library (FONT_DIR), which draws with them from the next drawing on.
--
-- The library ships Noto Sans, Noto Sans Mono, Liberation Serif, Noto Sans Arabic and Noto Sans Hebrew. A text
-- whose characters no face of the machine or of those has (CJK, emoji and the Indic, South East Asian, Georgian,
-- Armenian and Ethiopic scripts) comes back from PREPARE with a mask, one bit for each pack below
-- (core/native/src/image/scripts.rs has the same bits). The pack is downloaded with curl, its SHA-256 compared
-- with the one pinned here, and moved into place only when it is the file that was pinned. Each file is at a
-- pinned commit of its upstream repository, never a branch.
--
--   FF.want(mask)      a drawing's missing bits: fetch each pack not fetched yet (nothing when fetch_fonts = false)
--   FF.init()          once the library is up: the folder of the fetched packs, if there is one, joins the fonts
--   FF.status()        for :checkhealth: what is fetched, what failed and why, whether fetching is off
--
-- A fetch that fails (no network, no curl, a file that is not the pinned one) logs, keeps the boxes of a missing
-- glyph, is not tried again in this session, and :checkhealth jupynvim names the pack and why.

local M = {}

-- Noto and its upstream: SIL Open Font License 1.1. The bits are the ones of scripts.rs: 0 CJK, 1 emoji, 4 to 19
-- the Noto Sans of one script each. (Bits 2 and 3 are the Liberation Sans and Mono packs of the metric families of
-- Arial and Courier, a later round.)
M.FETCH = {
  [0] = {
    name = "Noto Sans CJK SC", script = "Chinese, Japanese and Korean", size = 16437364,
    -- notofonts/noto-cjk at Sans2.004 (523d033d6c)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/noto-cjk/523d033d6cb47f4a80c58a35753646f5c3608a78/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Regular.otf",
      sha256 = "2c76254f6fc379fddfce0a7e84fb5385bb135d3e399294f6eeb6680d0365b74b",
      file = "NotoSansCJKsc-Regular.otf",
    } },
  },
  [1] = {
    name = "Noto Color Emoji", script = "emoji", size = 10673480,
    -- googlefonts/noto-emoji at v2.051 (8998f5dd68)
    files = { {
      url = "https://raw.githubusercontent.com/googlefonts/noto-emoji/8998f5dd683424a73e2314a8c1f1e359c19e8742/fonts/NotoColorEmoji.ttf",
      sha256 = "72a635cb3d2f3524c51620cdde406b217204e8a6a06c6a096ff8ed4b5fd6e27b",
      file = "NotoColorEmoji.ttf",
    } },
  },
  [4] = {
    name = "Noto Sans Devanagari", script = "Devanagari", size = 184228,
    -- notofonts/notofonts.github.io at NotoSansDevanagari-v2.007 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansDevanagari/unhinted/ttf/NotoSansDevanagari-Regular.ttf",
      sha256 = "9c7d935139ea6a1e6ad9dbac4f6d27ece1e04bca8123c8888d00a0f9df4724cd",
      file = "NotoSansDevanagari-Regular.ttf",
    } },
  },
  [5] = {
    name = "Noto Sans Bengali", script = "Bengali", size = 103704,
    -- notofonts/notofonts.github.io at NotoSansBengali-v3.011 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansBengali/unhinted/ttf/NotoSansBengali-Regular.ttf",
      sha256 = "5dceda02816fece18ea6796f474f5d3170f1d862f21b1e809cdc94b1caa4b6ec",
      file = "NotoSansBengali-Regular.ttf",
    } },
  },
  [6] = {
    name = "Noto Sans Gurmukhi", script = "Gurmukhi", size = 35956,
    -- notofonts/notofonts.github.io at NotoSansGurmukhi-v2.004 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansGurmukhi/unhinted/ttf/NotoSansGurmukhi-Regular.ttf",
      sha256 = "2454c944fda799d2861f11c03e492c453e33083dd1e8d99bd6baac8de71ad0f0",
      file = "NotoSansGurmukhi-Regular.ttf",
    } },
  },
  [7] = {
    name = "Noto Sans Gujarati", script = "Gujarati", size = 142760,
    -- notofonts/notofonts.github.io at NotoSansGujarati-v2.106 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansGujarati/unhinted/ttf/NotoSansGujarati-Regular.ttf",
      sha256 = "18727143b8eadade0a59dca80959ef784bf8d55e07285d1b4096594dbf829f0a",
      file = "NotoSansGujarati-Regular.ttf",
    } },
  },
  [8] = {
    name = "Noto Sans Tamil", script = "Tamil", size = 46600,
    -- notofonts/notofonts.github.io at NotoSansTamil-v2.004 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansTamil/unhinted/ttf/NotoSansTamil-Regular.ttf",
      sha256 = "6634d9cc97a726e670df41281dd32b167a6b9b71f2036e19671ff08fdde0c292",
      file = "NotoSansTamil-Regular.ttf",
    } },
  },
  [9] = {
    name = "Noto Sans Telugu", script = "Telugu", size = 165212,
    -- notofonts/notofonts.github.io at NotoSansTelugu-v2.005 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansTelugu/unhinted/ttf/NotoSansTelugu-Regular.ttf",
      sha256 = "dcb86a5da09365a2d73d725e429403dca988e6d50c1b1d564579a25dbc18bd29",
      file = "NotoSansTelugu-Regular.ttf",
    } },
  },
  [10] = {
    name = "Noto Sans Kannada", script = "Kannada", size = 135488,
    -- notofonts/notofonts.github.io at NotoSansKannada-v2.006 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansKannada/unhinted/ttf/NotoSansKannada-Regular.ttf",
      sha256 = "2870274619c2a4abe5d6b11fcb7c4a372eba765b6b7881d459b0eb0a609a68eb",
      file = "NotoSansKannada-Regular.ttf",
    } },
  },
  [11] = {
    name = "Noto Sans Malayalam", script = "Malayalam", size = 77312,
    -- notofonts/notofonts.github.io at NotoSansMalayalam-v2.104 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansMalayalam/unhinted/ttf/NotoSansMalayalam-Regular.ttf",
      sha256 = "cc39bb1f7d63b582a2aec1abf2469a43b805a3523a27e0a0eee8cd32702541d5",
      file = "NotoSansMalayalam-Regular.ttf",
    } },
  },
  [12] = {
    name = "Noto Sans Sinhala", script = "Sinhala", size = 90296,
    -- notofonts/notofonts.github.io at NotoSansSinhala-v3.000 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansSinhala/unhinted/ttf/NotoSansSinhala-Regular.ttf",
      sha256 = "46d5b54952a624e6e3981e0968aecc5464f3b1081131dd7a1fcd42fbf7966471",
      file = "NotoSansSinhala-Regular.ttf",
    } },
  },
  [13] = {
    name = "Noto Sans Thai", script = "Thai", size = 20960,
    -- notofonts/notofonts.github.io at NotoSansThai-v2.002 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansThai/unhinted/ttf/NotoSansThai-Regular.ttf",
      sha256 = "d4303fe9c63ebb72759ca8b6d2040c8ae81689f7d08d7b91c656154382b49313",
      file = "NotoSansThai-Regular.ttf",
    } },
  },
  [14] = {
    name = "Noto Sans Lao", script = "Lao", size = 21720,
    -- notofonts/notofonts.github.io at NotoSansLao-v2.003 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansLao/unhinted/ttf/NotoSansLao-Regular.ttf",
      sha256 = "d3976b0ac08702c54999ff42eae295d1597fd73b44e0c57d7f4917524e18afbe",
      file = "NotoSansLao-Regular.ttf",
    } },
  },
  [15] = {
    name = "Noto Sans Khmer", script = "Khmer", size = 67784,
    -- notofonts/notofonts.github.io at NotoSansKhmer-v2.004 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansKhmer/unhinted/ttf/NotoSansKhmer-Regular.ttf",
      sha256 = "60c10dbfae33a44f1897cd939789bd173aedb7c7dc0a9af389a737e33cb7e548",
      file = "NotoSansKhmer-Regular.ttf",
    } },
  },
  [16] = {
    name = "Noto Sans Myanmar", script = "Myanmar", size = 148628,
    -- notofonts/notofonts.github.io at NotoSansMyanmar-v2.107 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansMyanmar/unhinted/ttf/NotoSansMyanmar-Regular.ttf",
      sha256 = "f4be6ef43871516d8347c5217a2033991b8ecda2dd1200007c2fb431a66d64db",
      file = "NotoSansMyanmar-Regular.ttf",
    } },
  },
  [17] = {
    name = "Noto Sans Georgian", script = "Georgian", size = 35300,
    -- notofonts/notofonts.github.io at NotoSansGeorgian-v2.005 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansGeorgian/unhinted/ttf/NotoSansGeorgian-Regular.ttf",
      sha256 = "f4b229b126859725b75031dd8c051335d20c85e4eb6d525af28f3e83e471baa4",
      file = "NotoSansGeorgian-Regular.ttf",
    } },
  },
  [18] = {
    name = "Noto Sans Armenian", script = "Armenian", size = 18772,
    -- notofonts/notofonts.github.io at NotoSansArmenian-v2.008 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansArmenian/unhinted/ttf/NotoSansArmenian-Regular.ttf",
      sha256 = "73bde9f3c63aa5ed39236e8a2837224605210a98b54d65724676c0119fcaa24c",
      file = "NotoSansArmenian-Regular.ttf",
    } },
  },
  [19] = {
    name = "Noto Sans Ethiopic", script = "Ethiopic", size = 289244,
    -- notofonts/notofonts.github.io at NotoSansEthiopic-v2.102 (1daf901bd0)
    files = { {
      url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/1daf901bd023a3811498e0b7e7284694ae06307e/fonts/NotoSansEthiopic/unhinted/ttf/NotoSansEthiopic-Regular.ttf",
      sha256 = "86b9c07c049e68438388d00a34033fa28cabeef91b26e1bbed67512d360166d4",
      file = "NotoSansEthiopic-Regular.ttf",
    } },
  },
}

-- the lowest and highest bit of a pack
local FIRST, LAST = 0, 19

local function conf()
  local ok, J = pcall(require, "jupynvim")
  return (ok and type(J) == "table" and J.config) or {}
end

local function enabled() return conf().fetch_fonts ~= false end

-- where the packs go: one folder, the library reads every face in it
function M.dir() return vim.fn.stdpath("data") .. "/jupynvim/fonts" end

local state = {
  failed = {},     -- bit -> why
  fetching = {},   -- bit -> true while a download runs
  landed = {},     -- bit -> true once its files are in the folder and the library has them
  told = {},       -- bit -> true once the message went out
  inited = false,
  given = nil,     -- what the library was last given (see give_folder)
}
M._state = state

local function present(bit)
  local pack = M.FETCH[bit]
  if not pack then return false end
  for _, f in ipairs(pack.files) do
    if not vim.uv.fs_stat(M.dir() .. "/" .. f.file) then return false end
  end
  return true
end

local function log_warn(msg)
  local ok, log = pcall(require, "jupynvim.log")
  if ok and log and log.warn then log.warn(msg) end
end

local function human(bytes)
  if bytes >= 1048576 then return ("%.0f MB"):format(bytes / 1048576) end
  return ("%.0f KB"):format(bytes / 1024)
end

-- the font files in the folder, as one word: what the library was last given
local function listing()
  local names = vim.fn.glob(M.dir() .. "/*.[ot]t[fc]", false, true)
  table.sort(names)
  return table.concat(names, "\n")
end

-- The library takes the folder: one FONT_DIR call when the folder holds faces it was not given yet (the faces
-- of an earlier session at the start, and each pack as it lands).
local function give_folder()
  local now = listing()
  if now == "" or now == state.given then return end
  local ok, J = pcall(require, "jupynvim.notebook.image_job")
  if not ok then return end
  local n, err = J.font_dir(M.dir())
  if not n then return log_warn("font folder: " .. tostring(err)) end
  state.given = now
  return n
end

local function landed(bit)
  state.landed[bit] = true
  give_folder()
  local ok, Image = pcall(require, "jupynvim.notebook.image")
  if ok and Image._fonts_landed then Image._fonts_landed(bit) end
end

local function fail(bit, why)
  state.failed[bit] = why
  state.fetching[bit] = nil
  log_warn(("fonts: %s could not be fetched: %s"):format(M.FETCH[bit].name, why))
end

-- the SHA-256 of a file, asked of the tool the installer asks (never in this thread: cb(hex | nil))
local function sha256_of(path, cb)
  local function try(i)
    local cmds = { { "shasum", "-a", "256", path }, { "sha256sum", path } }
    local cmd = cmds[i]
    if not cmd then return cb(nil) end
    local ok = pcall(vim.system, cmd, { text = true }, function(r)
      vim.schedule(function()
        local hex = r.code == 0 and (r.stdout or ""):match("^(%x+)")
        if hex then cb(hex:lower()) else try(i + 1) end
      end)
    end)
    if not ok then try(i + 1) end
  end
  try(1)
end

-- one file of a pack: download to a name of its own, check it, move it into place; cb(true | false, why)
local function fetch_file(f, cb)
  local dir = M.dir()
  -- (another Neovim may be making the same folder: an error here is no failure, and a folder that
  -- cannot be made fails the download below, which says why)
  pcall(vim.fn.mkdir, dir, "p")
  local tmp = ("%s/%s.part.%d"):format(dir, f.file, vim.uv.os_getpid())
  local started = pcall(vim.system, { "curl", "-fsSL", "--retry", "2", "--max-time", "300", "-o", tmp, f.url }, {}, function(r)
    vim.schedule(function()
      if r.code ~= 0 then
        pcall(vim.uv.fs_unlink, tmp)
        return cb(false, ("curl exited with %d"):format(r.code))
      end
      sha256_of(tmp, function(hex)
        if not hex then
          pcall(vim.uv.fs_unlink, tmp)
          return cb(false, "no shasum or sha256sum to check the download with")
        end
        if hex ~= f.sha256 then
          pcall(vim.uv.fs_unlink, tmp)
          return cb(false, "the download is not the pinned file (SHA-256 " .. hex:sub(1, 12) .. " is not " .. f.sha256:sub(1, 12) .. ")")
        end
        local ok, err = vim.uv.fs_rename(tmp, dir .. "/" .. f.file)
        if not ok then
          pcall(vim.uv.fs_unlink, tmp)
          return cb(false, "could not move it into place: " .. tostring(err))
        end
        cb(true)
      end)
    end)
  end)
  if not started then cb(false, "curl is not installed") end
end

local function fetch(bit)
  local pack = M.FETCH[bit]
  state.fetching[bit] = true
  if not state.told[bit] then
    state.told[bit] = true
    vim.notify(("jupynvim: downloading %s (%s) to draw %s text in an SVG image; fetch_fonts = false turns this off")
      :format(pack.name, human(pack.size), pack.script), vim.log.levels.INFO)
  end
  local files, i = pack.files, 0
  local function nextfile()
    i = i + 1
    local f = files[i]
    if not f then
      state.fetching[bit] = nil
      return landed(bit)
    end
    if vim.uv.fs_stat(M.dir() .. "/" .. f.file) then return nextfile() end
    fetch_file(f, function(ok, why)
      if not ok then return fail(bit, why) end
      nextfile()
    end)
  end
  nextfile()
end

-- A drawing's missing bits: every pack that is not in the folder, not being fetched and not failed this session is
-- fetched; a pack that is in the folder (fetched by an earlier session) is the library's already, from M.init.
function M.want(mask)
  mask = tonumber(mask) or 0
  if mask == 0 then return end
  for bit = FIRST, LAST do
    if M.FETCH[bit] and math.floor(mask / 2 ^ bit) % 2 == 1
       and not state.fetching[bit] and not state.failed[bit] and not state.landed[bit] then
      if present(bit) then
        -- a session before this one fetched it: the library takes the folder once
        landed(bit)
      elseif enabled() then
        fetch(bit)
      end
    end
  end
end

-- The library is up: the faces an earlier session fetched are in the folder, and the library draws with them.
function M.init()
  if state.inited then return end
  state.inited = true
  give_folder()
end

-- for :checkhealth: { enabled, dir, fetched = { names }, failed = { { name, why } }, fetching = { names } }
function M.status()
  local st = { enabled = enabled(), dir = M.dir(), fetched = {}, failed = {}, fetching = {} }
  for bit = FIRST, LAST do
    local pack = M.FETCH[bit]
    if pack then
      if state.failed[bit] then
        st.failed[#st.failed + 1] = { name = pack.name, why = state.failed[bit] }
      elseif state.fetching[bit] then
        st.fetching[#st.fetching + 1] = pack.name
      elseif present(bit) then
        st.fetched[#st.fetched + 1] = pack.name
      end
    end
  end
  return st
end

return M
