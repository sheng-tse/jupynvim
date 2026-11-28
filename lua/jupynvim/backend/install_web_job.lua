-- The web engine's installs in the background, in a Neovim of their own,
-- so a download and its checks never block the editor:
--
--   nvim --clean --headless -l install_web_job.lua <plugin dir>
--       the helper (install.lua run_web_background): the web engine's first
--       request with no jupynvim-web in the plugin's place starts it
--   nvim --clean --headless -l install_web_job.lua <plugin dir> chrome <root> [true|false]
--       headless Chrome (web/chrome.lua install, for :JupynvimWeb install):
--       the pinned build, checked and unpacked under <root>, then started
--       once with the browser sandbox (web.sandbox; false: without it)
--
-- Notices (and headless Chrome's steps) go to stderr, and the last line on
-- stdout says how it went:
--
--   jnv-web ok                 jnv-chrome ok <path of the binary>
--   jnv-web fail <why>         jnv-chrome fail <why>
--
-- An installed build that did not start here says so on the line before
-- its ok line, in Chrome's words: jnv-chrome start sandbox <words> (the
-- browser sandbox cannot start here) or jnv-chrome start fail <words>.
--
-- It acts only as the script nvim -l runs (whose arguments are in _G.arg,
-- arg[0] naming the script); required as a module, by mistake or by a tool
-- loading every file, it does nothing.
local function own_args()
  local a = rawget(_G, "arg")
  if type(a) ~= "table" or type(a[0]) ~= "string" then return nil end
  local me = debug.getinfo(1, "S").source:gsub("^@", "")
  if vim.fn.fnamemodify(a[0], ":p") ~= vim.fn.fnamemodify(me, ":p") then return nil end
  return a
end
local args = own_args()
local dir = args and args[1]
if type(dir) ~= "string" or dir == "" then return {} end

vim.notify = function(msg) io.stderr:write(tostring(msg), "\n") end
local line
if args[2] == "chrome" then
  local root = args[3]
  local ok, done, what, start = pcall(function()
    if type(root) ~= "string" or root == "" then return false, "no folder to install into" end
    local Chrome = dofile(dir .. "/lua/jupynvim/web/chrome.lua")
    return Chrome._install_now(root, function(step) io.stderr:write("jnv-chrome: ", step, "\n") end,
      { sandbox = args[4] ~= "false" })
  end)
  if not ok then done, what, start = false, tostring(done), nil end
  if done and type(start) == "table" then
    io.stdout:write(("jnv-chrome start %s %s\n"):format(start.sandbox and "sandbox" or "fail",
      (tostring(start.words or start.why):gsub("\n", " "))))
  end
  line = done and ("jnv-chrome ok " .. tostring(what)) or ("jnv-chrome fail " .. tostring(what))
else
  local ok, done, why = pcall(function()
    local Install = dofile(dir .. "/lua/jupynvim/backend/install.lua")
    return Install.run_web(dir, { no_cargo = true })
  end)
  if not ok then done, why = false, tostring(done) end
  line = done and "jnv-web ok" or ("jnv-web fail " .. tostring(why))
end
io.stdout:write((line:gsub("\n", " ")), "\n")
io.stdout:flush()
return {}
