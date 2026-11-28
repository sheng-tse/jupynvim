-- The measurement hooks `bash tests/lib/open/lazyvim.sh check` gives the LazyVim
-- fixture: its options.lua loads the file JNV_FASTOPEN_HOOKS names and calls
-- on_lazyload("jupynvim") (the contract the fast-open harness uses too). Marks go to
-- the file JNV_FASTOPEN_MARKS names, one "<name> <epoch seconds> <text>" line each:
--
--   lazyload_jupynvim  the User LazyLoad of the jupynvim plugin
--   vimenter, verylazy VimEnter and the User VeryLazy lazy.nvim sends
--   offline            at VeryLazy: "ok", or what of the merged options would
--                      install something (a treesitter parser, a mason tool, a
--                      mason-lspconfig server) or leave an lspconfig server
--                      with mason on, a build of treesitter or mason on, or
--                      mason's refresh of its registry on;
--                      read from the plugins' merged opts, as LazyVim itself
--                      reads them
--   quit               just before the :qa! this file ends the run with, 2.6 s
--                      after VeryLazy, so the process tree can be watched for 2 s
local H = {}

local function now()
  local s, us = vim.uv.gettimeofday()
  return s + us / 1e6
end

local function mark(name, text)
  local path = vim.env.JNV_FASTOPEN_MARKS
  if not path or path == "" then return end
  local f = io.open(path, "a")
  if not f then return end
  f:write(string.format("%s %.6f %s\n", name, now(), text or ""))
  f:close()
end

local function offline()
  local bad = {}
  local function opts(name)
    return _G.LazyVim and _G.LazyVim.opts(name) or {}
  end
  local ts = opts("nvim-treesitter").ensure_installed or {}
  if #ts > 0 then bad[#bad + 1] = "nvim-treesitter would install " .. #ts .. " parsers" end
  local mason = opts("mason.nvim").ensure_installed or {}
  if #mason > 0 then bad[#bad + 1] = "mason.nvim would install " .. table.concat(mason, ",") end
  local rc = opts("mason.nvim").registry_cache
  if not rc or rc.refresh ~= false then bad[#bad + 1] = "mason.nvim would refresh its registry" end
  local ml = opts("mason-lspconfig.nvim").ensure_installed or {}
  if #ml > 0 then bad[#bad + 1] = "mason-lspconfig.nvim would install " .. table.concat(ml, ",") end
  for _, name in ipairs({ "nvim-treesitter", "mason.nvim" }) do
    local plugin = _G.LazyVim and _G.LazyVim.get_plugin(name)
    if plugin and plugin.build then bad[#bad + 1] = name .. " has a build" end
  end
  local servers = opts("nvim-lspconfig").servers or {}
  local n = 0
  for name, cfg in pairs(servers) do
    if name ~= "*" and cfg ~= false then
      n = n + 1
      if type(cfg) ~= "table" or cfg.mason ~= false then bad[#bad + 1] = "server " .. name .. " is left to mason" end
    end
  end
  if n == 0 then bad[#bad + 1] = "no lspconfig server found" end
  return #bad == 0 and "ok" or table.concat(bad, "; ")
end

function H.on_lazyload(name)
  vim.api.nvim_create_autocmd("User", {
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == name then mark("lazyload_" .. name) end
    end,
  })
  vim.api.nvim_create_autocmd("VimEnter", {
    once = true,
    callback = function() mark("vimenter") end,
  })
  vim.api.nvim_create_autocmd("User", {
    pattern = "VeryLazy",
    once = true,
    callback = function()
      mark("verylazy")
      local ok, res = pcall(offline)
      mark("offline", ok and res or ("error: " .. tostring(res)))
      vim.defer_fn(function()
        mark("quit")
        vim.cmd("qa!")
      end, 2600)
    end,
  })
end

return H
