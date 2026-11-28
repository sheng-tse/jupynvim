-- The entry module of the legacy framework model (see configs.lua beside it; the
-- real plugin's is lua/lspconfig.lua, a file here would sit loose beside the folder):
-- `require("lspconfig").name` is the config of that name, `.setup{}` its
-- setup. A name the configs table does not hold is looked up as a module
-- `lspconfig.configs.<name>` (where the real plugin keeps its server
-- definitions); one that is nowhere gets a setup that does nothing, as the
-- real one does after its warning.

local configs = require("lspconfig.configs")

return setmetatable({}, {
  __index = function(_, name)
    if rawget(configs, name) == nil then
      local ok, def = pcall(require, "lspconfig.configs." .. name)
      if ok and type(def) == "table" then
        configs[name] = def
      else
        return { setup = function() end }
      end
    end
    return rawget(configs, name)
  end,
})
