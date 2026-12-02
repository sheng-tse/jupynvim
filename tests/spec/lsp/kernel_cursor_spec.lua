-- The cursor position the kernel's client sends with completion and hover is
-- in code points, not bytes (lua/jupynvim/lsp/kernel.lua, code_and_cursor_for).
--
-- Jupyter's `cursor_pos` counts characters: docs/PROTOCOL.md ("The cursor's
-- offset in `code`, in characters") and docs/api.md ("counts code points"),
-- and the kernel uses it as such (ipykernel's position_to_cursor asserts
-- `0 <= offset <= len(text)`). The client used to sum the byte lengths of the
-- rows above the cursor and to add `pos.character` to them, so a cell with a
-- multibyte character above the cursor sent an offset past the end of the
-- code and the kernel answered no completion at all: `你好 = 1` under `pr`
-- completed nothing, while it does once the offset is the code points of the
-- text before the cursor.
--
-- `pos.character` is the client's offset encoding, utf-16 by default (Neovim's
-- own make_position_param), so a character outside the BMP is two units there
-- and one code point here: both halves are checked.
--
--   C1  an ASCII cell: the offset is the same as before (no byte/char gap)
--   C2  a multibyte row above the cursor: code points, not bytes, and the
--       byte count the old code sent is not what this sends
--   C3  multibyte text before the cursor on the cursor's own row
--   C4  an emoji before the cursor: utf-16 (2 units) to code points (1)
--   C5  the cursor at the start of a row
--   C6  a `pos.character` past the end of the row: the row's end
--   C7  a cell that is not the buffer's first rows: the offset from r.start
--   C8  `code` is the cell's own rows joined, and a row outside it answers nil
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/kernel_cursor_spec.lua" -c 'cquit 3'
-- from the repository root.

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

local K = require("jupynvim.lsp.kernel")

-- A notebook stand-in: one code cell over the buffer's rows `start`..`stop`
-- (0-based, `stop` exclusive), which is what cell_at_line answers.
local function nb_of(start, stop)
  return {
    cell_at_line = function() return "c1", { start = start, stop = stop } end,
    get_cell = function() return { cell_type = "code" } end,
  }
end

-- Ask the function for the offset of byte column `col` of buffer row `row`
-- (`o.character` sends another character than the row's own utf-16 index).
-- Returns code, the offset it answered, and the offset it should answer: the
-- code points of the cell's text before the cursor, counted by strchars().
local function ask(rows, row, col, o)
  o = o or {}
  local start, stop = o.start or 0, o.stop or #rows
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, rows)
  local line = rows[row + 1] or ""
  col = math.min(col, #line)
  local character = o.character or vim.str_utfindex(line, "utf-16", col, false)
  local ok, code, cursor_pos = pcall(K._code_and_cursor_for, buf,
    { line = row, character = character }, nb_of(start, stop))
  vim.api.nvim_buf_delete(buf, { force = true })
  if not ok then return nil, nil, nil, code end
  local lines = {}
  for i = start + 1, stop do lines[#lines + 1] = rows[i] end
  local text = table.concat(lines, "\n")
  local before = 0
  for i = 1, row - start do before = before + #lines[i] + 1 end
  return code, cursor_pos, vim.fn.strchars(text:sub(1, before + col)), text
end

-- ── C1 an ASCII cell ────────────────────────────────────────────────────────
local code, got, want = ask({ "print(1)", "abc" }, 1, 2)
chk("C1 an ASCII cell: the offset is the characters before the cursor", got == 11 and want == 11,
  ("got %s, want %s"):format(tostring(got), tostring(want)))
chk("C1 and for ASCII it is the byte count too", got == #("print(1)\nab"),
  ("got %s, the byte count is %d"):format(tostring(got), #("print(1)\nab")))

-- ── C2 a multibyte row above the cursor: the bug ────────────────────────────
-- "你好" is 2 characters and 6 bytes, so the old byte sum sent 10 for a
-- cursor that is 6 characters in: past the end of the 9-character code.
code, got, want = ask({ "你好", "abc" }, 1, 3)
chk("C2 a multibyte row above the cursor: the offset is in code points", got == 6 and want == 6,
  ("got %s, want %s"):format(tostring(got), tostring(want)))
chk("C2 and that is not the byte count the old code sent", got ~= 6 + 1 + 3,
  ("the byte count is %d, the answer is %s"):format(6 + 1 + 3, tostring(got)))
chk("C2 the byte count was past the end of the code (the kernel answered nothing)",
  vim.fn.strchars("你好\nabc") == 6 and 6 < 6 + 1 + 3,
  ("code is %d characters, the byte count %d"):format(vim.fn.strchars("你好\nabc"), 6 + 1 + 3))

-- ── C3 multibyte text before the cursor on the cursor's own row ─────────────
code, got, want = ask({ "print('你好')", "x = 你好" }, 1, 7)
chk("C3 multibyte text before the cursor on its own row", got == want and want == 17,
  ("got %s, want %s"):format(tostring(got), tostring(want)))

-- ── C4 an emoji before the cursor ───────────────────────────────────────────
-- one code point, two utf-16 units: reading pos.character as a count would
-- answer one more
code, got, want = ask({ "a😀b" }, 0, 5)
chk("C4 an emoji before the cursor is one code point", got == 2 and want == 2,
  ("got %s, want %s"):format(tostring(got), tostring(want)))
chk("C4 while its utf-16 index is 3", vim.str_utfindex("a😀b", "utf-16", 5, false) == 3,
  tostring(vim.str_utfindex("a😀b", "utf-16", 5, false)))

-- ── C5 the cursor at the start of a row ─────────────────────────────────────
code, got, want = ask({ "你好", "abc" }, 1, 0)
chk("C5 the cursor at the start of a row: the rows above it and a newline", got == 3 and want == 3,
  ("got %s, want %s"):format(tostring(got), tostring(want)))

-- ── C6 a character past the end of the row ──────────────────────────────────
code, got, want = ask({ "你好", "abc" }, 1, 3, { character = 999 })
chk("C6 a pos.character past the row's end: the end of the row", got == 6 and want == 6,
  ("got %s, want %s"):format(tostring(got), tostring(want)))

-- ── C7 a cell that is not the buffer's first rows ───────────────────────────
code, got, want, text = ask({ "# a title", "", "你好", "abc" }, 3, 3, { start = 2, stop = 4 })
chk("C7 a cell below other rows: code is the cell's own rows", text == "你好\nabc",
  vim.inspect(tostring(text)))
chk("C7 and the offset counts from the cell's first row", got == 6 and want == 6,
  ("got %s, want %s"):format(tostring(got), tostring(want)))

-- ── C8 the code, and a row the cell does not hold ───────────────────────────
code, got, want, text = ask({ "a = 1", "b = 2", "c = 3" }, 1, 5, { start = 0, stop = 2 })
chk("C8 code is the cell's rows joined with a newline", code == "a = 1\nb = 2", vim.inspect(code))
chk("C8 the offset of the last character of it", got == 11 and want == 11,
  ("got %s, want %s"):format(tostring(got), tostring(want)))
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a = 1", "b = 2" })
local out = { pcall(K._code_and_cursor_for, buf, { line = 5, character = 0 }, nb_of(0, 2)) }
vim.api.nvim_buf_delete(buf, { force = true })
chk("C8 a row the cell does not hold answers nil", out[1] == true and out[2] == nil,
  vim.inspect({ out[2], out[3] }))

if fails == 0 then
  io.write("\nALL KERNEL CURSOR CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nKERNEL CURSOR: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
