-- LazyVim loads this before its plugins. Measurement hooks are loaded here
-- when a test names a file in JNV_FASTOPEN_HOOKS: the file returns a table
-- whose on_lazyload(name) installs what it records for that plugin's load.
local hooks = vim.env.JNV_FASTOPEN_HOOKS
if hooks and hooks ~= "" then
  local H = dofile(hooks)
  if type(H) == "table" and type(H.on_lazyload) == "function" then
    H.on_lazyload("jupynvim")
  end
end
