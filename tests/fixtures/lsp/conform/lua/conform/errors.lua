-- The error codes of the conform.nvim stand-in (lua/conform/init.lua).
local M = {}

M.ERROR_CODE = {
  TIMEOUT = 1,
  RUNTIME = 2,
  CONFLICT = 3,
}

---@param code integer
---@return integer a vim.log.levels value
function M.level_for_code(code)
  if code == M.ERROR_CODE.CONFLICT then return vim.log.levels.WARN end
  return vim.log.levels.ERROR
end

---An error of a formatter that ran (as opposed to one of the setup)
---@param code integer
---@return boolean
function M.is_execution_error(code)
  return code == M.ERROR_CODE.TIMEOUT or code == M.ERROR_CODE.RUNTIME
end

return M
