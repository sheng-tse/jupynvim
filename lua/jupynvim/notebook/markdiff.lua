-- Marks kept when they did not change (D16).
--
-- A notebook's frames are extmarks in its `border_ns`. Clearing the namespace and setting every mark again on each
-- render made Neovim draw the whole page again on every key (each mark set marks its line for a redraw, and so did
-- the clear). A render now goes through this module: a pass (`begin`, any number of `put`s, `finish`) writes only
-- the marks that differ from the pass before.
--
-- A mark is identified by its owner (a cell's id, or a name a writer makes up) and its ordinal among that owner's
-- marks in the pass: the slot `slots[owner][k]` holds the extmark id and the options the mark was last set with.
-- `put` compares the options with the slot's (`equal`, deep, allocation-free). Equal options mean the mark is right
-- when it is where it should be, which is read from Neovim by its id (typing moves marks: one pushed along by text
-- at its column, one whose range grew); a mark in the right place is kept with no write. A mark in the wrong place,
-- or one whose options changed, is written under its own id; a slot with no mark (a new owner, a mark another writer
-- deleted) is a new mark. `finish` deletes the slots a pass did not put (an owner gone, fewer marks).
--
-- After a pass every mark is what the same pass after a clear would have made, in its gravity and in its place among
-- the marks of its position, which is the order Neovim draws them in. Neovim keeps the marks of one position sorted
-- by gravity (left first), and among marks of the same gravity in an order of its own that follows the order they
-- were made in (a mark made later goes after the first one there, not after the last). Two things would break that:
-- - A write under an id at an unchanged position (an unranged mark) is a revision in place: Neovim keeps the mark
--   where it stands and takes the new flags without moving it. A slot that changes gravity there (the footer taking
--   the slot of the left gravity spacer when an output region goes) would stay drawn before the spacer. Such a mark
--   is deleted first and made again. A revision that keeps the gravity keeps the place a clear would give it too.
-- - A mark made at a position (new, moved there, ranged, or made again) lands among the marks of its gravity there
--   by Neovim's rule, not by the order of the puts, and a mark gone from a position leaves the others as they were
--   made. The pass notes each such position, and `finish` makes the marks of one gravity there again in the order
--   they were put when two or more share it: what a clear and the same puts would give.
--
-- Every write to a notebook's `border_ns` in lua/ goes through here (spec SR). A writer outside a pass (a mark set
-- between two renders to hide a separator the moment it is restored) calls `mark_full` afterwards: the next pass
-- clears the namespace and makes every mark again, so nothing a writer left behind outlives it.
--
-- The options table handed to `put` is kept as it is until the next pass: it must not be changed afterwards.
local api = vim.api

local M = {}

-- API calls made through this module, by kind, which a test reads
M._calls = { set = 0, del = 0, clear = 0, get = 0 }
local calls = M._calls

local POS = 4294967296   -- a position's key: row * POS + col

local function state(nb)
  local st = nb._md
  if not st then
    st = { slots = {}, ord = {}, byid = {}, full = true, seq = 0,
      stats = { kept = 0, set = 0, moved = 0, del = 0, regrouped = 0 } }
    nb._md = st
  end
  return st
end

-- Deep equality of plain values (tables with the same keys and equal values). No allocation: it runs once per mark
-- per render.
local function equal(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  local n = 0
  for k, v in next, a do
    local w = b[k]
    if w == nil or not equal(v, w) then return false end
    n = n + 1
  end
  for _ in next, b do n = n - 1 end
  return n == 0
end
M.equal = equal

-- A position where a mark was made, moved to or from, or deleted in this pass (none in a pass after a clear: it
-- makes every mark in the order of the puts)
local function touch(st, row, col)
  if st.cleared then return end
  local d = st.dirty
  if not d then
    d = {}
    st.dirty = d
  end
  d[row * POS + col] = true
end

-- A pass starts: the namespace is cleared first when something outside a pass wrote to it (or this is the first).
function M.begin(nb)
  local st = state(nb)
  if st.full then
    calls.clear = calls.clear + 1
    pcall(api.nvim_buf_clear_namespace, nb.buf, nb.border_ns, 0, -1)
    st.slots = {}
    st.ord = {}
    st.byid = {}
    st.cleared = true
  else
    for owner in pairs(st.ord) do st.ord[owner] = 0 end
    st.cleared = false
  end
  st.dirty = nil
  st.seq = 0
  local s = st.stats
  s.kept, s.set, s.moved, s.del, s.regrouped = 0, 0, 0, 0, 0
end

-- Put the mark `opts` at (row, col) for `owner`. Returns true and the mark's id, or false and the error (a spec the
-- buffer cannot hold); never raises. A put that fails where a mark stood takes the old mark away: what a clear
-- and a rebuild would have done.
function M.put(nb, owner, row, col, opts)
  local st = state(nb)
  local buf, ns = nb.buf, nb.border_ns
  local k = (st.ord[owner] or 0) + 1
  st.ord[owner] = k
  local seq = st.seq + 1
  st.seq = seq
  local slots = st.slots[owner]
  if not slots then
    slots = {}
    st.slots[owner] = slots
  end
  local s = slots[k]
  local ranged = opts.end_row ~= nil or opts.end_col ~= nil
  local same = false
  local pos
  if s then
    same = equal(s.opts, opts)
    -- where the mark is now (typing moves marks); only a mark whose options are unchanged needs its range as well
    calls.get = calls.get + 1
    local okp
    okp, pos = pcall(api.nvim_buf_get_extmark_by_id, buf, ns, s.id, { details = same and ranged })
    if not okp or pos[1] == nil then
      st.byid[s.id] = nil
      s, same = nil, false         -- another writer took it away (or cleared the namespace): a mark of its own again
    elseif same and pos[1] == row and pos[2] == col
      and (not ranged or (pos[3] and pos[3].end_row == (opts.end_row or row)
        and (opts.end_col == nil or pos[3].end_col == opts.end_col))) then
      st.stats.kept = st.stats.kept + 1
      s.seq = seq
      return true, s.id
    end
  end
  calls.set = calls.set + 1
  local ok, id
  if s then
    -- under its own id. Neovim revises an unranged mark that stays where it is in place, and makes any other one
    -- again where it goes; a revision that would change the gravity is made again here (see the header).
    local made = pos[1] ~= row or pos[2] ~= col or ranged or s.ranged
    if not made and (s.opts.right_gravity == false) ~= (opts.right_gravity == false) then
      calls.del = calls.del + 1
      pcall(api.nvim_buf_del_extmark, buf, ns, s.id)
      made = true
    end
    opts.id = s.id
    ok, id = pcall(api.nvim_buf_set_extmark, buf, ns, row, col, opts)
    opts.id = nil
    if not ok then
      -- the old mark goes: the spec that failed would have been no mark at all
      calls.del = calls.del + 1
      pcall(api.nvim_buf_del_extmark, buf, ns, s.id)
      st.byid[s.id] = nil
      slots[k] = nil
      touch(st, pos[1], pos[2])
      return false, id
    end
    if made then
      touch(st, pos[1], pos[2])
      touch(st, row, col)
    end
    if same then st.stats.moved = st.stats.moved + 1 else st.stats.set = st.stats.set + 1 end
    s.opts, s.ranged, s.seq = opts, ranged, seq
    return true, s.id
  end
  ok, id = pcall(api.nvim_buf_set_extmark, buf, ns, row, col, opts)
  if not ok then
    slots[k] = nil
    return false, id
  end
  st.stats.set = st.stats.set + 1
  s = { id = id, opts = opts, ranged = ranged, seq = seq }
  slots[k] = s
  st.byid[id] = s
  touch(st, row, col)
  return true, id
end

-- put that raises what it cannot place (for a mark the render has no use for failing silently)
function M.put_strict(nb, owner, row, col, opts)
  local ok, id = M.put(nb, owner, row, col, opts)
  if not ok then error(id, 2) end
  return id
end

local function by_seq(a, b) return a.seq < b.seq end

-- The marks of one gravity at a position, made again in the order they were put (two or more)
local function remake(st, buf, ns, row, col, list)
  if not list or #list < 2 then return end
  table.sort(list, by_seq)
  for _, s in ipairs(list) do
    calls.del = calls.del + 1
    pcall(api.nvim_buf_del_extmark, buf, ns, s.id)
  end
  for _, s in ipairs(list) do
    calls.set = calls.set + 1
    s.opts.id = s.id
    pcall(api.nvim_buf_set_extmark, buf, ns, row, col, s.opts)
    s.opts.id = nil
  end
  st.stats.regrouped = st.stats.regrouped + #list
end

-- A pass ends: the marks it did not put are deleted, and the positions the pass changed get their marks in order.
function M.finish(nb)
  local st = state(nb)
  local buf, ns = nb.buf, nb.border_ns
  local ord = st.ord
  local byid = st.byid
  for owner, slots in pairs(st.slots) do
    local n = ord[owner] or 0
    for k, s in pairs(slots) do
      if k > n then
        if not st.cleared then
          calls.get = calls.get + 1
          local okp, pos = pcall(api.nvim_buf_get_extmark_by_id, buf, ns, s.id, {})
          if okp and pos[1] then touch(st, pos[1], pos[2]) end
        end
        calls.del = calls.del + 1
        st.stats.del = st.stats.del + 1
        pcall(api.nvim_buf_del_extmark, buf, ns, s.id)
        byid[s.id] = nil
        slots[k] = nil
      end
    end
    if next(slots) == nil then st.slots[owner] = nil end
  end
  for owner in pairs(ord) do
    if not st.slots[owner] then ord[owner] = nil end
  end
  local dirty = st.dirty
  st.dirty = nil
  if dirty then
    for key in pairs(dirty) do
      local row = math.floor(key / POS)
      local col = key - row * POS
      calls.get = calls.get + 1
      local okl, here = pcall(api.nvim_buf_get_extmarks, buf, ns, { row, col }, { row, col }, {})
      if okl and #here >= 2 then
        local left, right
        for _, m in ipairs(here) do
          local s = byid[m[1]]
          if s then
            if s.opts.right_gravity == false then
              left = left or {}
              left[#left + 1] = s
            else
              right = right or {}
              right[#right + 1] = s
            end
          end
        end
        remake(st, buf, ns, row, col, left)
        remake(st, buf, ns, row, col, right)
      end
    end
  end
  st.full = false
end

-- Something outside a pass wrote to the namespace (or cleared it): the next pass starts from nothing.
function M.mark_full(nb)
  state(nb).full = true
end

return M
