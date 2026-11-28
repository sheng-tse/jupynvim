-- The terminal's identity (lua/jupynvim/notebook/image_term.lua): graphics are drawn only for a terminal that
-- names itself Ghostty or kitty, so what names a terminal is a rule of its own, pure functions of an environment
-- table or of a name. Run with
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/image_term_spec.lua" -c "cquit 3"
--
-- E  of_env: the kitty markers, every other terminal's markers (one row each), GNU screen, a plain xterm, and
--    the order the markers are read in
-- N  of_name: an XTVERSION answer or a tmux client's terminal name
-- K  of_env asked for the kitty markers only (what an environment says inside tmux)

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

local ok_mod, T = pcall(require, "jupynvim.notebook.image_term")
chk("the module loads", ok_mod and type(T) == "table", tostring(T))
if not ok_mod then
  io.write(("\nIMAGE-TERM: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end

local function env(t) return function(k) return t[k] end end
local function of_env(t, kitty_only)
  local id, why = T.of_env(env(t), kitty_only)
  return id, why
end

-- ══ E. of_env ═════════════════════════════════════════════════════════════
do
  -- the kitty markers (what the editor took for a terminal with graphics before the question existed)
  local kitty = {
    { "TERM_PROGRAM ghostty", { TERM_PROGRAM = "ghostty", TERM = "xterm-256color" } },
    { "TERM_PROGRAM Ghostty (case)", { TERM_PROGRAM = "Ghostty", TERM = "xterm-256color" } },
    { "TERM xterm-ghostty", { TERM = "xterm-ghostty" } },
    { "TERM xterm-kitty", { TERM = "xterm-kitty" } },
    { "KITTY_WINDOW_ID", { KITTY_WINDOW_ID = "3", TERM = "xterm-256color" } },
    { "GHOSTTY_RESOURCES_DIR", { GHOSTTY_RESOURCES_DIR = "/Applications/Ghostty.app/Contents/Resources/ghostty", TERM = "xterm-256color" } },
    { "KITTY_WINDOW_ID with no TERM", { KITTY_WINDOW_ID = "1" } },
  }
  for _, row in ipairs(kitty) do
    local id, why = of_env(row[2])
    chk("E1 " .. row[1] .. " is kitty, with a reason", id == "kitty" and type(why) == "string" and #why > 0, tostring(id) .. " " .. tostring(why))
  end

  -- every other terminal the environment names (families.md F2 M7): text at once, nothing written
  local other = {
    { "TERM_PROGRAM Apple_Terminal", { TERM_PROGRAM = "Apple_Terminal", TERM = "xterm-256color" } },
    { "TERM_PROGRAM iTerm.app", { TERM_PROGRAM = "iTerm.app", TERM = "xterm-256color" } },
    { "TERM_PROGRAM vscode", { TERM_PROGRAM = "vscode", TERM = "xterm-256color" } },
    { "TERM_PROGRAM WezTerm", { TERM_PROGRAM = "WezTerm", TERM = "xterm-256color" } },
    { "TERM_PROGRAM WarpTerminal", { TERM_PROGRAM = "WarpTerminal", TERM = "xterm-256color" } },
    { "TERM_PROGRAM Hyper", { TERM_PROGRAM = "Hyper", TERM = "xterm-256color" } },
    { "TERM_PROGRAM Tabby", { TERM_PROGRAM = "Tabby", TERM = "xterm-256color" } },
    { "LC_TERMINAL iTerm2", { LC_TERMINAL = "iTerm2", TERM = "xterm-256color" } },
    { "WEZTERM_PANE", { WEZTERM_PANE = "4", TERM = "xterm-256color" } },
    { "KONSOLE_VERSION", { KONSOLE_VERSION = "230804", TERM = "xterm-256color" } },
    { "VTE_VERSION", { VTE_VERSION = "7200", TERM = "xterm-256color" } },
    { "WT_SESSION", { WT_SESSION = "6c0c3b1a-0000-0000-0000-000000000000", TERM = "xterm-256color" } },
    { "ALACRITTY_WINDOW_ID", { ALACRITTY_WINDOW_ID = "94", TERM = "xterm-256color" } },
    { "TERMINAL_EMULATOR JetBrains-JediTerm", { TERMINAL_EMULATOR = "JetBrains-JediTerm", TERM = "xterm-256color" } },
    { "TERM linux", { TERM = "linux" } },
    { "TERM vt100", { TERM = "vt100" } },
    { "TERM vt220", { TERM = "vt220" } },
    { "TERM dumb", { TERM = "dumb" } },
    { "TERM alacritty", { TERM = "alacritty" } },
    { "TERM foot", { TERM = "foot" } },
    { "TERM foot-extra", { TERM = "foot-extra" } },
    { "TERM wezterm", { TERM = "wezterm" } },
    { "TERM rxvt", { TERM = "rxvt" } },
    { "TERM rxvt-unicode-256color", { TERM = "rxvt-unicode-256color" } },
    { "TERM eterm", { TERM = "eterm" } },
    { "TERM eterm-color", { TERM = "eterm-color" } },
    { "TERM konsole", { TERM = "konsole" } },
    { "TERM konsole-256color", { TERM = "konsole-256color" } },
    { "TERM putty", { TERM = "putty" } },
    { "TERM putty-256color", { TERM = "putty-256color" } },
    { "TERM cygwin", { TERM = "cygwin" } },
  }
  for _, row in ipairs(other) do
    local id, why = of_env(row[2])
    chk("E2 " .. row[1] .. " is other, with a reason", id == "other" and type(why) == "string" and #why > 0, tostring(id) .. " " .. tostring(why))
  end

  -- GNU screen takes an APC for its own hardstatus command (families.md F2 M17)
  chk("E3 STY (GNU screen's own variable) is other", of_env({ STY = "1234.pts-0.host", TERM = "screen" }) == "other")
  chk("E3a STY with the xterm TERM a screen window may have is other", of_env({ STY = "1234.pts-0.host", TERM = "xterm-256color" }) == "other")
  chk("E3b TERM screen outside tmux (TMUX unset) is other", of_env({ TERM = "screen" }) == "other")
  chk("E3c TERM screen-256color outside tmux is other", of_env({ TERM = "screen-256color" }) == "other")
  chk("E3d TERM screen.xterm-256color outside tmux is other", of_env({ TERM = "screen.xterm-256color" }) == "other")
  local id_in_tmux = of_env({ TERM = "screen-256color", TMUX = "socket,123,0" })
  chk("E3e TERM screen-256color with TMUX set is tmux's own: not named other here", id_in_tmux == "unknown", tostring(id_in_tmux))
  chk("E3f TERM tmux-256color is not named other", of_env({ TERM = "tmux-256color", TERM_PROGRAM = "tmux" }) == "unknown")
  -- screen inside Ghostty (the environment of the window it was started in is kept by screen): the APC would go
  -- to screen, so screen wins over the Ghostty variables it carries
  chk("E3g a screen window started in Ghostty (STY and the Ghostty variables) is other", of_env({ STY = "1.pts", TERM = "screen",
      TERM_PROGRAM = "ghostty", GHOSTTY_RESOURCES_DIR = "/x" }) == "other")

  -- a terminal that names nothing: asked, not assumed
  local plain = { { "xterm-256color alone", { TERM = "xterm-256color" } }, { "xterm", { TERM = "xterm" } },
                  { "TERM_PROGRAM tmux with TERM tmux-256color", { TERM_PROGRAM = "tmux", TERM = "tmux-256color" } },
                  { "nothing at all", {} } }
  for _, row in ipairs(plain) do
    local id, why = of_env(row[2])
    chk("E4 " .. row[1] .. " is unknown, with a reason", id == "unknown" and type(why) == "string" and #why > 0, tostring(id) .. " " .. tostring(why))
  end

  -- the order: the kitty markers come before the other terminals' (a Ghostty window the user started
  -- VS Code's terminal in names both), and a kitty TERM_PROGRAM before a stray TERM
  chk("E5 the kitty markers are read before the other terminals'", of_env({ TERM_PROGRAM = "vscode", GHOSTTY_RESOURCES_DIR = "/x", TERM = "xterm-256color" }) == "kitty")
  chk("E5a TERM xterm-kitty is kitty whatever else is set", of_env({ TERM = "xterm-kitty", VTE_VERSION = "7200" }) == "kitty")
  -- the reason names the variable that decided
  local _, why = of_env({ TERM_PROGRAM = "iTerm.app", TERM = "xterm-256color" })
  chk("E6 the reason of an other terminal names the variable and its value", why:find("TERM_PROGRAM", 1, true) and why:find("iTerm.app", 1, true), why)
  _, why = of_env({ KITTY_WINDOW_ID = "3" })
  chk("E6a the reason of a kitty terminal names its variable", why:find("KITTY_WINDOW_ID", 1, true), why)
  -- an empty value is a value in the environment (the old rule took KITTY_WINDOW_ID= as kitty)
  chk("E7 a variable set to the empty string still counts for the kitty markers, as before", of_env({ KITTY_WINDOW_ID = "", TERM = "xterm-256color" }) == "kitty")
  chk("E7a an empty WEZTERM_PANE names no terminal", of_env({ WEZTERM_PANE = "", TERM = "xterm-256color" }) == "unknown")
  chk("E7b an empty STY names no terminal", of_env({ STY = "", TERM = "xterm-256color" }) == "unknown")
end

-- ══ N. of_name ════════════════════════════════════════════════════════════
do
  local rows = {
    { "ghostty 1.3.1", "kitty" },
    { "ghostty 1.2.0-dev", "kitty" },
    { "Ghostty 1.3", "kitty" },
    { "kitty(0.35.2)", "kitty" },
    { "kitty", "kitty" },
    { "WezTerm 20240203-110809-5046fc22", "other" },
    { "XTerm(390)", "other" },
    { "iTerm2 3.5.0", "other" },
    { "foot(1.18.0)", "other" },
    { "contour 0.4.0", "other" },
    { "Konsole 24.02", "other" },
    { "mintty 3.7.0", "other" },
    { "libvterm", "other" },
    { "tmux 3.5a", nil },
    { "tmux next-3.6", nil },
    { "", nil },
    { "   ", nil },
  }
  for _, row in ipairs(rows) do
    local id, why = T.of_name(row[1])
    chk(("N1 of_name(%q) is %s"):format(row[1], tostring(row[2])), id == row[2], tostring(id))
    if row[2] then chk(("N1a of_name(%q) gives its reason"):format(row[1]), type(why) == "string" and #why > 0) end
  end
  chk("N2 of_name(nil) is nil", T.of_name(nil) == nil)
  chk("N2a of_name of a table is nil", T.of_name({}) == nil)
  chk("N3 a name with trailing space or a newline is read as its words", T.of_name("ghostty 1.3.1\n") == "kitty" and T.of_name("  WezTerm 2024 ") == "other")
  -- a terminal whose name merely contains kitty after its first word is not kitty
  chk("N4 'not-kitty 1' is another terminal", T.of_name("not-kitty 1") == "other")
end

-- ══ K. of_env for the kitty markers only ═════════════════════════════════
do
  chk("K1 inside tmux the kitty variables name kitty", of_env({ KITTY_WINDOW_ID = "3", TMUX = "x", TERM = "tmux-256color" }, true) == "kitty")
  chk("K2 inside tmux a leaked other terminal's variable is not read", of_env({ TERM_PROGRAM = "vscode", TMUX = "x", TERM = "tmux-256color" }, true) == "unknown")
  chk("K3 inside tmux a leaked STY is not read either", of_env({ STY = "1.pts", TMUX = "x", TERM = "tmux-256color" }, true) == "unknown")
  chk("K4 nothing is unknown", of_env({}, true) == "unknown")
end

if fails == 0 then
  io.write("\nALL IMAGE-TERM CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nIMAGE-TERM: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
