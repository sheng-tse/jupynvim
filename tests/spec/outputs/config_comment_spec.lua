-- The image size the comment above `image_rows` in lua/jupynvim/init.lua names
-- ("Default RxC", or "Default: none" when there is no cap), and the one
-- the config examples of README.md and docs/configuration.md show, are the
-- defaults the code has. The comment said 32x96 for a long time while the
-- defaults were 16 rows by 48 columns (#46); this keeps the three in step. The
-- defaults are numbers, or both nil (no cap: an image shows at its natural
-- size, scaled to fit).
--
-- The block of every option in docs/configuration.md and the README's keymaps
-- table (#54) are checked whole: each option and each key with the default the
-- code has, none missing and none the code does not know.
--
-- Headless, no kernel and no backend: the files are read as text and compared
-- with `require("jupynvim").config` before setup() has run.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n")
    fails = fails + 1
  end
end

local function read_lines(path)
  local f = assert(io.open(path, "r"), "cannot open " .. path)
  local lines = {}
  for line in f:lines() do lines[#lines + 1] = line end
  f:close()
  return lines
end

local cfg = require("jupynvim").config
local none = cfg.image_rows == nil and cfg.image_cols == nil
chk("config has numeric image_rows and image_cols, or neither",
    none or (type(cfg.image_rows) == "number" and type(cfg.image_cols) == "number"),
    ("rows=%s cols=%s"):format(tostring(cfg.image_rows), tostring(cfg.image_cols)))

-- init.lua: walk up from the `image_rows =` line through the comment block
-- right above it and take the "Default RxC" or "Default: none" it states.
local init = read_lines(root .. "/lua/jupynvim/init.lua")
local at
for i, line in ipairs(init) do
  if line:match("^%s*image_rows%s*=") then at = i; break end
end
chk("init.lua has an image_rows line", at ~= nil)
if at then
  local stated_rows, stated_cols, stated_none
  local i = at - 1
  while i >= 1 and init[i]:match("^%s*%-%-") do
    local r, c = init[i]:match("Default (%d+)x(%d+)")
    if r then stated_rows, stated_cols = tonumber(r), tonumber(c) end
    if init[i]:find("Default: none", 1, true) then stated_none = true end
    i = i - 1
  end
  chk("the comment above image_rows states a Default RxC or Default: none",
      (stated_rows ~= nil) ~= (stated_none == true),
      "no single 'Default <rows>x<cols>' or 'Default: none' in the comment block above line " .. at)
  if none then
    chk("the comment says Default: none, as the config has no cap",
        stated_none == true and stated_rows == nil,
        ("comment says %s, config is nil x nil"):format(stated_rows and (stated_rows .. "x" .. stated_cols) or "none"))
  else
    chk("the comment's Default RxC equals the config's image_rows x image_cols",
        stated_rows == cfg.image_rows and stated_cols == cfg.image_cols,
        ("comment says %sx%s, config is %sx%s"):format(
          tostring(stated_rows), tostring(stated_cols), tostring(cfg.image_rows), tostring(cfg.image_cols)))
  end
end

-- README.md and docs/configuration.md: every `image_rows = <v>,` and
-- `image_cols = <v>,` of their config examples is the default as well: `nil`
-- exactly when the default is nil, else the number.
local readme = read_lines(root .. "/README.md")
local in_readme = #readme
vim.list_extend(readme, read_lines(root .. "/docs/configuration.md"))
local rows, cols = {}, {}
local function value(v) return v == "nil" and "nil" or tonumber(v) end
local readme_rows = 0
for i, line in ipairs(readme) do
  if i == in_readme + 1 then readme_rows = #rows end
  local r = line:match("^%s*image_rows%s*=%s*(%w+)%s*,")
  if r then rows[#rows + 1] = value(r) end
  local c = line:match("^%s*image_cols%s*=%s*(%w+)%s*,")
  if c then cols[#cols + 1] = value(c) end
end
chk("README.md and docs/configuration.md show image_rows and image_cols",
    readme_rows >= 1 and #rows > readme_rows and #cols == #rows,
    ("found %d image_rows and %d image_cols lines"):format(#rows, #cols))
local readme_ok = #rows >= 1 and #cols >= 1
local want_rows = cfg.image_rows == nil and "nil" or cfg.image_rows
local want_cols = cfg.image_cols == nil and "nil" or cfg.image_cols
for _, v in ipairs(rows) do if v ~= want_rows then readme_ok = false end end
for _, v in ipairs(cols) do if v ~= want_cols then readme_ok = false end end
for i = 1, #rows do rows[i] = tostring(rows[i]) end
for i = 1, #cols do cols[i] = tostring(cols[i]) end
chk("their image_rows and image_cols equal the config defaults", readme_ok,
    ("docs rows={%s} cols={%s}, config %sx%s"):format(
      table.concat(rows, ","), table.concat(cols, ","), tostring(cfg.image_rows), tostring(cfg.image_cols)))

-- The lua block under "## Every option" runs with a setup() that keeps its
-- table, so a value is compared as the code has it.
do
  local text = table.concat(read_lines(root .. "/docs/configuration.md"), "\n")
  local at = text:find("\n## Every option\n", 1, true)
  local block = at and text:sub(at):match("```lua\n(.-)\n```")
  local shown
  local f = block and load(block, "=docs/configuration.md", "t", {
    require = function() return { setup = function(o) shown = o end } end })
  local ran = f and pcall(f)
  chk("docs/configuration.md's block of every option runs", ran and type(shown) == "table", tostring(block and #block))
  local wrong = {}
  for k, v in pairs(shown or {}) do
    -- smooth_scroll is read with no entry in the defaults: unset is off
    local want = cfg[k]
    if k == "smooth_scroll" and want == nil then want = false end
    if not vim.deep_equal(v, want) then
      wrong[#wrong + 1] = ("%s = %s, the code has %s"):format(k, vim.inspect(v), vim.inspect(want))
    end
  end
  for k in pairs(cfg) do
    if (shown or {})[k] == nil then wrong[#wrong + 1] = k .. " is not shown" end
  end
  -- an option whose default is nil is in no table: its line is in the block
  for _, k in ipairs({ "image_rows", "image_cols", "image_memory_mb", "core_path" }) do
    if not (block or ""):find("\n  " .. k .. " = nil,", 1, true) then wrong[#wrong + 1] = k .. " = nil is not shown" end
  end
  table.sort(wrong)
  chk("docs/configuration.md shows every option with its default", #wrong == 0, table.concat(wrong, "; "))
end

-- The rows `| \`action\` | \`key\` | ... |` of the README against the defaults of
-- lua/jupynvim/notebook/keymaps.lua.
do
  local defaults = require("jupynvim.notebook.keymaps").defaults
  local seen, wrong = {}, {}
  for _, line in ipairs(read_lines(root .. "/README.md")) do
    local name, lhs = line:match("^| `([%l_]+)` | `([^`]+)` | ")
    if name then
      seen[name] = true
      if not defaults[name] then wrong[#wrong + 1] = name .. " is no action"
      elseif defaults[name].lhs ~= lhs then wrong[#wrong + 1] = ("%s is %s, the code has %s"):format(name, lhs, defaults[name].lhs) end
    end
  end
  for name in pairs(defaults) do
    if not seen[name] then wrong[#wrong + 1] = name .. " is not listed" end
  end
  table.sort(wrong)
  chk("the README's keymaps table lists every action with its default key", #wrong == 0, table.concat(wrong, "; "))
end

if fails == 0 then
  io.write("\nALL CONFIG COMMENT CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nCONFIG COMMENT: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
