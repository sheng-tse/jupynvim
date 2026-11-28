-- Restrict LSP diagnostics to code-cell line ranges.
--
-- basedpyright (and any other Python LSP) treats the whole notebook buffer as
-- one Python file, so it complains about markdown text, separator markers,
-- and rendered Out[N] headers. This module wraps `vim.diagnostic.handlers`
-- so that for jupynvim buffers, diagnostics outside code cells are filtered
-- out before being shown. Non-jupynvim buffers are untouched.

local M = {}

local function filter_for_buf(bufnr, diagnostics)
  local ok, CV = pcall(require, "jupynvim.lsp.codeview")
  if not ok then return diagnostics end
  -- The rows that are source of a code cell: the layout is the one the text
  -- sync uses, built once per change of the buffer (never one per show).
  local layout = CV.layout(bufnr)
  if not layout then return diagnostics end
  local is_code = layout.is_code
  local out = {}
  for _, d in ipairs(diagnostics) do
    if is_code[d.lnum] then table.insert(out, d) end
  end
  return out
end

function M.setup()
  if M._installed then return end
  M._installed = true
  for _, name in ipairs({ "virtual_text", "signs", "underline", "virtual_lines" }) do
    local orig = vim.diagnostic.handlers[name]
    if orig and type(orig.show) == "function" then
      local wrapped = setmetatable({}, { __index = orig })
      wrapped.show = function(ns, bufnr, diagnostics, opts)
        diagnostics = filter_for_buf(bufnr, diagnostics)
        return orig.show(ns, bufnr, diagnostics, opts)
      end
      if type(orig.hide) == "function" then
        wrapped.hide = function(...) return orig.hide(...) end
      end
      vim.diagnostic.handlers[name] = wrapped
    end
  end
end

return M
