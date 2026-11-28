-- Which terminal is this? Pure functions, no state: image.lua keeps what the answers decide.
--
-- Pictures are drawn only for a terminal that names itself Ghostty or kitty and confirms a medium (a
-- query answer alone does not say that Unicode placeholders are drawn: WezTerm and Konsole answer OK to a=q
-- and draw none). The name comes from:
--
--   of_env(getenv)      the process's environment: "kitty", "other" (a terminal that is not Ghostty or kitty,
--                       or GNU screen) or "unknown" (it names nothing), and the reason in words
--   of_name(name)       an XTVERSION answer or a tmux client's terminal name: "kitty", "other" or nil (tmux's
--                       own answer, nothing to learn from it), and the reason
--
-- "other" is decided at once and writes nothing (text mode); "unknown" is asked.

local M = {}

-- TERM_PROGRAM values (lower case) of terminals that do not draw Kitty graphics placeholders
local PROGRAMS = {
  ["apple_terminal"] = true, ["iterm.app"] = true, ["vscode"] = true, ["wezterm"] = true,
  ["warpterminal"] = true, ["hyper"] = true, ["tabby"] = true,
}
-- variables the other terminals set in their own windows (set, not empty)
local MARKERS = { "WEZTERM_PANE", "KONSOLE_VERSION", "VTE_VERSION", "WT_SESSION", "ALACRITTY_WINDOW_ID" }
-- TERM values (lower case): exact names, and prefixes (rxvt-unicode, eterm-color, konsole-256color, putty-256color,
-- foot-extra, alacritty-direct)
local TERMS = { ["linux"] = true, ["vt100"] = true, ["vt220"] = true, ["dumb"] = true, ["wezterm"] = true,
                ["cygwin"] = true, ["alacritty"] = true, ["foot"] = true }
local TERM_PREFIXES = { "alacritty-", "foot-", "rxvt", "eterm", "konsole", "putty" }

local function set(v) return v ~= nil and v ~= "" end

-- the kitty markers: what the editor took for a terminal with graphics before there was a question (a name
-- containing ghostty or kitty in TERM_PROGRAM or TERM, or a variable of either terminal, set at all)
local function kitty_markers(getenv, term_program, term)
  for _, v in ipairs({ { "TERM_PROGRAM", term_program }, { "TERM", term } }) do
    local l = v[2] and v[2]:lower()
    if l and (l:find("ghostty", 1, true) or l:find("kitty", 1, true)) then return "kitty", v[1] .. "=" .. v[2] end
  end
  if getenv("KITTY_WINDOW_ID") ~= nil then return "kitty", "KITTY_WINDOW_ID is set" end
  if getenv("GHOSTTY_RESOURCES_DIR") ~= nil then return "kitty", "GHOSTTY_RESOURCES_DIR is set" end
  return nil
end

function M.of_env(getenv, kitty_only)
  local term_program, term = getenv("TERM_PROGRAM"), getenv("TERM")
  -- GNU screen takes an APC for its own hardstatus command and prints nothing of it: nothing is written to it,
  -- and its own variable decides before the variables of the terminal the window was started in (screen keeps
  -- them; a Ghostty variable there says nothing of where this window is shown)
  if not kitty_only and set(getenv("STY")) then
    return "other", "GNU screen (STY=" .. getenv("STY") .. ")"
  end
  local k, why = kitty_markers(getenv, term_program, term)
  if k then return k, why end
  if kitty_only then return "unknown", "no kitty variable in the environment" end
  if term_program and PROGRAMS[term_program:lower()] then return "other", "TERM_PROGRAM=" .. term_program end
  local lc = getenv("LC_TERMINAL")
  if lc and lc:lower() == "iterm2" then return "other", "LC_TERMINAL=" .. lc end
  for _, name in ipairs(MARKERS) do
    if set(getenv(name)) then return "other", name .. " is set" end
  end
  local te = getenv("TERMINAL_EMULATOR")
  if te and te:lower():find("jediterm", 1, true) then return "other", "TERMINAL_EMULATOR=" .. te end
  if term then
    local t = term:lower()
    if TERMS[t] then return "other", "TERM=" .. term end
    for _, pre in ipairs(TERM_PREFIXES) do
      if t:sub(1, #pre) == pre then return "other", "TERM=" .. term end
    end
    -- screen's own TERM outside tmux (inside tmux TERM is screen-256color too, and TMUX is set)
    if t:sub(1, 6) == "screen" and not set(getenv("TMUX")) then return "other", "GNU screen (TERM=" .. term .. ")" end
  end
  if term == nil then return "unknown", "TERM is not set" end
  return "unknown", "the environment names no terminal (TERM=" .. term .. ")"
end

-- An XTVERSION answer ("ghostty 1.3.1", "kitty(0.35.2)", "WezTerm 20240203-110809-5046fc22", "XTerm(390)") or a
-- tmux client's terminal name (the same text). tmux names itself to a program inside it ("tmux 3.5a"): that is
-- not the terminal, so it says nothing.
function M.of_name(name)
  if type(name) ~= "string" then return nil end
  local s = name:match("^%s*(.-)%s*$")
  if s == "" then return nil end
  local l = s:lower()
  if l:find("ghostty", 1, true) or l:sub(1, 5) == "kitty" then return "kitty", s end
  if l:sub(1, 5) == "tmux " then return nil end
  return "other", s
end

return M
