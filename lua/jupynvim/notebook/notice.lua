-- The one-line notice a notebook shows when its backend was lost or came back.
--
-- It is a window-local winbar in the JupynvimRestartNotice group, a default
-- link to WarningMsg that the palette's warn token (JupynvimPal_warn) takes
-- over once the palette is derived and while 'termguicolors' is on (without
-- the library and with 'termguicolors' off it stays), so the colorscheme's
-- warning color shows and the user can override the group. The
-- window's own winbar is saved first and put back when the notice goes. A
-- global autocmd follows the notice to any window that comes to show the
-- notebook, and takes a notice Neovim remembered for a buffer (it restores a
-- buffer's window options when the buffer comes back to a window) off a
-- notebook that has none by now; it is made with the first notice and stays,
-- since a notice can end while its notebook is hidden.
--
-- A line that names a way back has forms (lua/jupynvim/backend/recover.lua,
-- M._own_forms), and each window shows the one that fits its own width: the
-- winbar is fitted again when a window is resized, the editor is, or a tab
-- page is entered. The notice's text stays whole.

local Notebook = require("jupynvim.notebook")
local Log = require("jupynvim.log")

local M = {}

M.HL = "JupynvimRestartNotice"
local GROUP = "jupynvim_notice"
local BAR_PREFIX = "%#" .. M.HL .. "#"
local KEEP = 20   -- texts kept in nb._notice_log

-- The blanks before the text on the winbar: the notice starts at the third
-- cell, as it does in the reference render. The notify texts and
-- nb._notice_log do not hold them.
M.INDENT = 2
local BLANKS = (" "):rep(M.INDENT)

-- The two hooks Recover.install sets: the forms registered for a whole text
-- (nil when it has none), and the form of them that fits `room` cells. Without
-- them every notice is shown whole.
M.forms_of = function(_) return nil end
M.fit = function(_, _, whole) return whole end

local TOKEN = "JupynvimPal_warn"
-- The group links to the token by a link this module set (not a default one:
-- the group's default stays WarningMsg, which a `hi clear` gives back).
local token_linked = false

-- The palette's warn token takes the group over once the library gave a
-- palette, while 'termguicolors' is on (the token is a gui color: with it off
-- the row would show no color, where WarningMsg's cterm color shows), and
-- only while the group is the plugin's: its default link, or the link to the
-- token this module set. A group the user set (colors, or a link of their
-- own, to WarningMsg too) is theirs, and it stays. Without tokens (no library,
-- or a derivation that failed) the group is on WarningMsg.
function M._link_token(tokens)
  local hl = vim.api.nvim_get_hl(0, { name = M.HL })
  local default = hl.default == true and hl.link == "WarningMsg"
  local ours = token_linked and hl.link == TOKEN and not hl.default
  if tokens and vim.o.termguicolors then
    if default then
      vim.api.nvim_set_hl(0, M.HL, { link = TOKEN })
      token_linked = true
    end
  elseif ours then
    -- the default link again, the default flag with it
    vim.cmd("highlight clear " .. M.HL)
    vim.api.nvim_set_hl(0, M.HL, { link = "WarningMsg", default = true })
    token_linked = false
  end
end

-- Set once a notice asked for the palette: nothing loads before the first
-- notice, and a colorscheme after that asks again (its `hi clear` drops the
-- link, and a palette equal to the last one fires no event), and so does a
-- change of 'termguicolors'.
local follows_palette = false
local function follow_palette()
  if not follows_palette then
    follows_palette = true
    vim.api.nvim_create_autocmd("OptionSet", {
      group = vim.api.nvim_create_augroup("jupynvim_notice_tgc", { clear = true }),
      pattern = "termguicolors",
      callback = function() pcall(follow_palette) end,
    })
  end
  require("jupynvim.palette").when_ready(M._link_token)
end

function M.setup_highlights()
  vim.api.nvim_set_hl(0, M.HL, { link = "WarningMsg", default = true })
  if follows_palette then pcall(follow_palette) end
end

-- The winbar string for a notice text: the group, the blanks (M.INDENT), the
-- text (a percent sign is doubled so it shows as itself), the point where a
-- line too long for the window is cut, and the reset. The point is after the
-- text, so the window loses the end of the notice and keeps its start; with no
-- point Neovim cuts from the left.
function M.winbar(text)
  return BAR_PREFIX .. BLANKS .. (text:gsub("%%", "%%%%")) .. "%<%*"
end

local function local_winbar(win)
  return vim.api.nvim_get_option_value("winbar", { win = win, scope = "local" })
end

-- The winbar a window had before our notice, for a window that carries the
-- notice with nothing saved: one made by a :split or :tab split while the
-- notice shows starts from a copy of the notice (window-local options are
-- copied, window variables are not). It takes the saved winbar of the window
-- the split came from (the previous window, which is none in the WinNew of a
-- :tab split), then of the first other window showing the notebook that has
-- one. nil when no such window exists.
local function inherited_winbar(win, buf)
  local cands = {}
  if win == vim.api.nvim_get_current_win() then
    local alt = vim.fn.win_getid(vim.fn.winnr("#"))
    if alt ~= 0 then cands[1] = alt end
  end
  for _, w in ipairs(vim.fn.win_findbuf(buf)) do cands[#cands + 1] = w end
  for _, w in ipairs(cands) do
    if w ~= win and vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == buf
        and vim.w[w].jupynvim_notice ~= nil then
      local saved = vim.w[w].jupynvim_prev_winbar
      if saved ~= nil then return saved end
    end
  end
end

-- Puts the right winbar on one window: the notice of the notebook it shows,
-- or, when it carries a notice of ours for a buffer that has none now, the
-- winbar it had before.
function M.apply(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then return end
  local buf = vim.api.nvim_win_get_buf(win)
  local nb = Notebook.get(buf)
  local text = nb and nb.notice and nb.notice.text
  if text then
    -- a notice with forms shows the one that fits this window
    local shown = text
    local forms = nb.notice.forms
    if forms then
      local ok, fitted = pcall(M.fit, forms, vim.api.nvim_win_get_width(win) - M.INDENT, text)
      if ok and type(fitted) == "string" then shown = fitted end
    end
    local bar = M.winbar(shown)
    if vim.w[win].jupynvim_notice == nil then
      local cur = local_winbar(win)
      -- Neovim remembers a buffer's window options and puts them back when
      -- the buffer comes back to a window: that is our own notice, not the
      -- winbar the window had, which stays what it was saved as (or, for a
      -- window made by a split, what the window it came from had).
      if cur:sub(1, #BAR_PREFIX) == BAR_PREFIX then
        cur = vim.w[win].jupynvim_prev_winbar or inherited_winbar(win, buf) or ""
      end
      vim.w[win].jupynvim_prev_winbar = cur
    end
    if local_winbar(win) ~= bar then
      vim.api.nvim_set_option_value("winbar", bar, { win = win, scope = "local" })
    end
    vim.w[win].jupynvim_notice = bar
  elseif vim.w[win].jupynvim_notice ~= nil or local_winbar(win):sub(1, #BAR_PREFIX) == BAR_PREFIX then
    -- (the second test: the notice Neovim remembered for a buffer that has
    -- none by now)
    -- an empty saved value means "use the global winbar"
    vim.api.nvim_set_option_value("winbar", vim.w[win].jupynvim_prev_winbar or "",
      { win = win, scope = "local" })
    vim.w[win].jupynvim_notice = nil
  end
end

-- The windows of `wins` that show a notebook whose notice has forms take their
-- winbar again, fitted to the width they have now. Every other window is left
-- alone, so a resize costs a table read for it.
local function refit(wins)
  for _, win in ipairs(wins) do
    if vim.api.nvim_win_is_valid(win) then
      local nb = Notebook.get(vim.api.nvim_win_get_buf(win))
      if nb and nb.notice and nb.notice.forms then
        local ok, err = pcall(M.apply, win)
        if not ok then Log.warn("notice: the winbar of window " .. win .. " was not fitted: " .. tostring(err)) end
      end
    end
  end
end

local function ensure_autocmd()
  -- a group that does not exist is an error, not an empty list
  local ok, list = pcall(vim.api.nvim_get_autocmds, { group = GROUP })
  if ok and #list > 0 then return end
  local g = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinNew", "WinEnter" }, {
    group = g,
    callback = function()
      M.apply(vim.api.nvim_get_current_win())
    end,
  })
  -- the width a window has changed: the windows Neovim names, every window
  -- when the editor itself was resized, the windows of a tab page entered
  vim.api.nvim_create_autocmd("WinResized", {
    group = g,
    callback = function()
      -- Neovim names the windows; a WinResized run by hand (doautocmd) names
      -- none, and every window of the tab page is looked at then
      local ev = vim.v.event
      local wins = type(ev) == "table" and ev.windows or nil
      refit(wins and #wins > 0 and wins or vim.api.nvim_tabpage_list_wins(0))
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = g,
    callback = function() refit(vim.api.nvim_list_wins()) end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = g,
    callback = function() refit(vim.api.nvim_tabpage_list_wins(0)) end,
  })
end

-- The windows showing the notebook take the change, and its frames are drawn
-- again (the text area lost or gained a row). A window that cannot take it is
-- logged and left as it is: the recovery that called this goes on without the
-- line.
local function update(nb)
  if not vim.api.nvim_buf_is_valid(nb.buf) then return end
  for _, win in ipairs(vim.fn.win_findbuf(nb.buf)) do
    local ok, err = pcall(M.apply, win)
    if not ok then Log.warn("notice: the winbar of window " .. win .. " was not set: " .. tostring(err)) end
  end
  pcall(function()
    require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(nb.buf))
  end)
end

-- Shows `text` on the notebook, replacing any notice it has. kind is one of
-- "restarting", "kernel", "restored" or "blocked".
function M.set(nb, kind, text)
  nb.notice = { kind = kind, text = text, forms = M.forms_of(text) }
  local log = nb._notice_log
  if not log then log = {}; nb._notice_log = log end
  log[#log + 1] = text
  if #log > KEEP then table.remove(log, 1) end
  local ok, err = pcall(ensure_autocmd)
  if not ok then Log.warn("notice: the autocmd was not made: " .. tostring(err)) end
  if not follows_palette then pcall(follow_palette) end
  update(nb)
end

-- Removes the notice, only when `kind` is nil or is the kind it has.
function M.clear(nb, kind)
  local n = nb.notice
  if not n or (kind ~= nil and n.kind ~= kind) then return end
  nb.notice = nil
  update(nb)
end

return M
