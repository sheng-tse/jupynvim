-- The bytes of the images an open sent as stand-ins (core/src/notebook/lazy.rs,
-- D31, D32), fetched from the notebook's own backend when they near a window.
--
-- sync_view (image.lua) names the stand-ins in view or near it at each pass:
-- Fetch.begin(), Fetch.want(entry, class, distance) for each, Fetch.done().
-- Once a turn of the loop, Fetch.flush() sends for each backend one
-- output_bytes request of the wanted stand-ins of one session: those in view
-- before those near the window, the nearest first, up to 4 MiB of bytes (at
-- least one stand-in), and no other while it is in flight. A stand-in no
-- longer wanted when the request goes (scrolled past) is not fetched.
--
-- On the answer, each stand-in still in the model takes its bytes there (the
-- output's data[mime] holds the image itself from then on, as an open without
-- stand-ins gave it) and its entry is probed and prepared with its rows kept
-- (Image._lazy_landed). A member the backend no longer has answers nil: the
-- entry fails as an image that cannot be read does (Image._lazy_failed). The
-- answer for a key released while its request was in flight is dropped.
--
-- Fetch.get(buf, stand_in, cb) fetches one stand-in at once for a command that
-- needs its bytes (:JupynvimSaveImage): cb(bytes) or cb(nil, why).

local M = {}

M.MAX_BYTES = 4 * 1024 * 1024

local want = {}       -- key -> { e = entry, rank = 1 (visible) or 2 (near), dist = lines or nil }
local inflight = {}   -- key -> the stand-in its request carries
local gone = {}       -- key -> true: released while its request is in flight
local busy = {}       -- client -> true: its request is in flight
local scheduled = false

-- (a spec reads what was sent: M._sent, one { client, session, keys, bytes, ranks } a request, while M._record)
M._record = false
M._sent = {}
M._busy = busy
M._inflight = inflight

local function Image() return require("jupynvim.notebook.image") end
local function Notebook() return require("jupynvim.notebook") end

-- the notebook's own backend (a remote notebook its remote, a local one the local backend)
function M._client_of(nb)
  local ok, cl = pcall(function() return require("jupynvim")._nb_client(nb) end)
  if ok then return cl end
  return nil
end

function M.begin() want = {} end

function M.want(e, cls, dist)
  want[e.key] = { e = e, rank = cls == "visible" and 1 or 2, dist = tonumber(dist) }
end

function M.done()
  if scheduled or next(want) == nil then return end
  scheduled = true
  vim.schedule(function()
    scheduled = false
    local ok, err = pcall(M.flush)
    if not ok then require("jupynvim.log").warn("image fetch: " .. tostring(err)) end
  end)
end

-- the key is not shown any more: not fetched, and an answer on its way is dropped
function M.drop(key)
  want[key] = nil
  if inflight[key] ~= nil then gone[key] = true end
end

-- The output of `nb` that holds the very stand-in `s` (at the place its
-- reference names, else anywhere in that cell), or nil when none does: a run,
-- a clear or a reopen put other tables there.
local function holder(nb, s)
  local ref = s.jnv_ref
  local cell = nb and type(ref) == "table" and nb.get_cell and nb:get_cell(ref.cell_id)
  if not cell then return nil end
  local mime = ref.mime
  local outs = cell.outputs or {}
  local o = outs[tonumber(ref.index) or 0]
  if type(o) == "table" and type(o.data) == "table" and o.data[mime] == s then return o.data, mime end
  for _, x in ipairs(outs) do
    if type(x) == "table" and type(x.data) == "table" and x.data[mime] == s then return x.data, mime end
  end
  return nil
end

-- the bytes take the stand-in's place in the model
local function into_model(nb, s, bytes)
  local data, mime = holder(nb, s)
  if data then data[mime] = bytes end
end

local function order(a, b)
  if a.rank ~= b.rank then return a.rank < b.rank end
  local da, db = a.dist or math.huge, b.dist or math.huge
  if da ~= db then return da < db end
  return a.key < b.key
end

local function send(cl, list)
  local I = Image()
  local first = list[1]
  local sid = first.nb.session_id
  local refs, keys, stands, nbs, ranks = {}, {}, {}, {}, {}
  local total = 0
  for _, w in ipairs(list) do
    if w.nb.session_id == sid then
      local n = tonumber(w.e.lazy.bytes) or 0
      if #refs > 0 and total + n > M.MAX_BYTES then break end
      total = total + n
      refs[#refs + 1] = w.e.lazy.jnv_ref
      keys[#keys + 1] = w.key
      stands[#stands + 1] = w.e.lazy
      nbs[#nbs + 1] = w.nb
      ranks[#ranks + 1] = w.rank
    end
  end
  for i, key in ipairs(keys) do
    want[key] = nil
    inflight[key] = stands[i]
  end
  busy[cl] = true
  if M._record then
    M._sent[#M._sent + 1] = { client = cl, session = sid, keys = keys, bytes = total, ranks = ranks }
  end
  cl:call("output_bytes", { session_id = sid, refs = refs }, function(err, res)
    busy[cl] = nil
    local items = type(res) == "table" and type(res.items) == "table" and res.items or {}
    for i, key in ipairs(keys) do
      local s = stands[i]
      if inflight[key] == s then inflight[key] = nil end
      if gone[key] then
        gone[key] = nil
      else
        local item = items[i]
        if item == vim.NIL then item = nil end
        if err ~= nil then
          I._lazy_failed(key, "its bytes could not be fetched: " .. tostring(err), s)
        elseif type(item) ~= "string" then
          I._lazy_failed(key, nil, s)
        else
          into_model(nbs[i], s, item)
          I._lazy_landed(key, item, s)
        end
      end
    end
    -- what is wanted meanwhile goes next
    M.done()
  end)
end

-- One request for each backend with nothing in flight, of what is wanted now.
function M.flush()
  local I = Image()
  local entries = I._registry.entries
  local per = {}       -- client -> list of wanted
  local clients = {}
  for key, w in pairs(want) do
    local e = w.e
    local keep = entries[key] == e and e.lazy ~= nil and not e.failed and inflight[key] == nil
    local nb = keep and e.fetch and Notebook().get(e.fetch.buf) or nil
    local cl = nb and nb.session_id and M._client_of(nb) or nil
    if not cl then
      want[key] = nil
    elseif not busy[cl] then
      local list = per[cl]
      if not list then list = {}; per[cl] = list; clients[#clients + 1] = cl end
      w.key, w.nb = key, nb
      list[#list + 1] = w
    end
  end
  for _, cl in ipairs(clients) do
    local list = per[cl]
    table.sort(list, order)
    send(cl, list)
  end
end

-- One stand-in's bytes now, for a command: cb(bytes) or cb(nil, why). The
-- model and every entry that stands for it take them, as a fetch near a
-- window would.
function M.get(buf, s, cb)
  local nb = Notebook().get(buf)
  local cl = nb and nb.session_id and M._client_of(nb)
  if not cl then return cb(nil, "the notebook's backend is not running") end
  cl:call("output_bytes", { session_id = nb.session_id, refs = { s.jnv_ref } }, function(err, res)
    local item = type(res) == "table" and type(res.items) == "table" and res.items[1] or nil
    if item == vim.NIL then item = nil end
    if err ~= nil then return cb(nil, tostring(err)) end
    if type(item) ~= "string" then return cb(nil, "the image is no longer in the notebook") end
    into_model(nb, s, item)
    local I = Image()
    for key, e in pairs(I._registry.entries) do
      if e.lazy == s then
        want[key] = nil
        I._lazy_landed(key, item, s)
      end
    end
    cb(item)
  end)
end

-- for a spec: nothing wanted, nothing in flight
function M._reset()
  want, gone = {}, {}
  for k in pairs(inflight) do inflight[k] = nil end
  for k in pairs(busy) do busy[k] = nil end
  M._sent = {}
end

return M
