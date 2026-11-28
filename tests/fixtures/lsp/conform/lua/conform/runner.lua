-- The stand-in's conform.runner (see init.lua): build_context, the context conform 016802d gives a formatter
-- (lua/conform/runner.lua), written from its behavior and kept to what a notebook meets. conform takes a buffer whose
-- 'buftype' is not "" (a notebook's is "acwrite"), or one with no name, for one with no file: the formatter is told
-- it formats `<cwd>/unnamed_temp` (with the extension of the buffer's filetype) and its folder is Neovim's working
-- folder. Any other buffer gives its own name and folder. A formatter with stdin = false gets a temporary file
-- named by its tmpfile_format (by default `.conform.$RANDOM.$FILENAME`) in that folder, or at that path when the
-- format is absolute. The stand-in's formatters and its availability checks read the context only through
-- `require("conform.runner").build_context`, as conform's do, so a caller that wraps it is read.
local M = {}

-- conform's extensions for the filetypes that differ from their extension (conform.ft_to_ext)
local FT_TO_EXT = {
  elixir = "ex", graphql = "gql", javascript = "js", javascriptreact = "jsx", markdown = "md", perl = "pl",
  python = "py", ruby = "rb", rust = "rs", typescript = "ts", typescriptreact = "tsx",
}

M.build_context = function(bufnr, config, range)
  if bufnr == nil or bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  local filename = vim.api.nvim_buf_get_name(bufnr)
  local shiftwidth = vim.bo[bufnr].shiftwidth
  if shiftwidth == 0 then shiftwidth = vim.bo[bufnr].tabstop end
  if vim.bo[bufnr].buftype ~= "" then filename = "" end
  local dirname
  if filename == "" then
    dirname = vim.fn.getcwd()
    filename = dirname .. "/unnamed_temp"
    local ft = vim.bo[bufnr].filetype
    if ft and ft ~= "" then filename = filename .. "." .. (FT_TO_EXT[ft] or ft) end
  else
    dirname = vim.fs.dirname(filename)
  end
  if type(config) == "table" and not config.stdin then
    local template = config.tmpfile_format or ".conform.$RANDOM.$FILENAME"
    local tmpname = template:gsub("$RANDOM", tostring(math.random(1000000, 9999999)))
      :gsub("$FILENAME", vim.fs.basename(filename))
    if tmpname:sub(1, 1) == "/" then
      filename = tmpname
    else
      filename = vim.fs.dirname(filename) .. "/" .. tmpname
    end
  end
  return { buf = bufnr, filename = filename, dirname = dirname, range = range, shiftwidth = shiftwidth }
end

return M
