-- Outputs arriving in a notebook the way a kernel's events make them arrive, for the specs of the
-- language-server and save code (tests/spec/lsp). `dofile` it in a Neovim that has the plugin on its
-- runtime path; every function loads the plugin lazily.
--
--   O.arrive(buf, idx, text)      cell `idx` gets one stdout stream `text` as its outputs and the notebook's
--                                 frame clock is asked for what a kernel event asks for (init.lua,
--                                 M._handle_cell_event: the 'modified' flag, the cell's prefetch, its output
--                                 rows and a render), so the rows change in the buffer's next frame
--   O.arrive_now(buf, idx, text)  the same outputs, written to the buffer's rows at once (a frame in the middle
--                                 of a flight: the output sync of that cell)
--   O.settled(buf, ms)            waits until no frame of the buffer is on its way or running and its frame
--                                 clock is not held (a save event holds it); true when it came to that
--   O.accept(buf, item)           the completion `item` (an entry of vim.fn.complete_info({ "items" }), which carries
--                                 the language server's item) accepted as <C-y> accepts it, on every supported
--                                 Neovim: the cases that draw outputs while a completion menu is open accept the
--                                 item after the menu has been open a while

local O = {}

local function cell_of(buf, idx)
  local nb = require("jupynvim.notebook").get(buf)
  assert(nb, "no notebook in buffer " .. tostring(buf))
  local cell = nb.cells[idx]
  assert(cell, "no cell " .. tostring(idx))
  return nb, cell
end

local function set_outputs(cell, text)
  cell.outputs = { { output_type = "stream", name = "stdout", text = text } }
end

function O.arrive(buf, idx, text)
  local nb, cell = cell_of(buf, idx)
  set_outputs(cell, text)
  require("jupynvim.notebook.frame").request(nb, { modified = true, prefetch = cell.id, sync = cell.id, render = true })
end

function O.arrive_now(buf, idx, text)
  local nb, cell = cell_of(buf, idx)
  set_outputs(cell, text)
  require("jupynvim")._apply_output_sync(nb, { [cell.id] = true })
end

function O.settled(buf, ms)
  local Frame = require("jupynvim.notebook.frame")
  -- (a tree whose frame clock has no hold is never held)
  local held = Frame.held or function() return false end
  return vim.wait(ms or 3000, function() return not Frame.pending(buf) and not held(buf) end, 5)
end

-- A headless Neovim has no popup menu to pick an item from with <C-n>. What <C-y> does is to make the item
-- v:completed_item and fire CompleteDone with v:event.reason "accept", where vim.lsp.completion applies the item's
-- additional edits (or resolves it first). nvim_exec_autocmds fills no v:event, and Neovim reads that as no accept: 0.11
-- ignores the event, and accepts at the <Esc> that leaves insert mode only in 0.12, which reads the item set as
-- v:completed_item as accepted there. So the event is fired with the v:event an accept has, as seen from the one
-- handler that reads it, and v:completed_item is emptied afterwards, so that no CompleteDone after it (that <Esc>) applies
-- the item a second time.
function O.accept(buf, item)
  if item == nil then return end
  vim.v.completed_item = item
  local get = vim.api.nvim_get_vvar
  vim.api.nvim_get_vvar = function(name, ...)
    if name == "event" then return { reason = "accept", complete_word = item.word, complete_type = "eval" } end
    return get(name, ...)
  end
  local ok, err = pcall(vim.api.nvim_exec_autocmds, "CompleteDone", { buffer = buf })
  vim.api.nvim_get_vvar = get
  vim.v.completed_item = vim.empty_dict()
  if not ok then error(err, 0) end
end

return O
