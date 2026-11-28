# Sending code from scripts

jupynvim is a notebook editor in VS Code's mold, so a `.py`, `.jl` or `.R` file gets no REPL of its own and no output under its lines. VS Code does the same: its Jupyter extension runs `# %%` cells, a selection or a whole file in the Interactive Window, a separate notebook-style pane, and never shows output inside the script. A built-in REPL would also need a second output renderer to keep in step with the notebook one, so scripts stay out of the core. What the plugin gives them is the kernel API ([api.md](api.md)), and anyone who wants send-to-kernel keys writes them in their own config. The recipe below is a few lines of that kind: it sends the current line, the selection or the `# %%` cell to a kernel and prints what comes back into a scratch buffer. jupynvim owns none of its keymaps.

## The recipe

Put it in your config, in any file that runs at startup.

<!-- recipe: send-to-kernel -->
```lua
local api = require("jupynvim.api")
local out, cr, from                    -- the scratch buffer; its last line ended in "\r"; the stream that wrote it
local function show(text, src)         -- add text to it as a terminal would, in a split below; src: the stream, or nil
  if not (out and vim.api.nvim_buf_is_valid(out)) then out = vim.api.nvim_create_buf(false, true) end
  if vim.fn.bufwinid(out) < 0 then vim.api.nvim_open_win(out, false, { split = "below", height = 10 }) end
  local last = vim.api.nvim_buf_get_lines(out, -2, -1, false)[1]   -- the same stream goes on from it
  text = ((not src or src ~= from) and last ~= "" and "\n" or "") .. text .. (not src and text ~= "" and "\n" or "")
  from = src                           -- a result, a display, an error or a note (src nil) gets lines of its own
  local lines = vim.split(last .. (cr and "\r" or "") .. text, "\n")
  for i, l in ipairs(lines) do cr = l:sub(-1) == "\r"; lines[i] = l:match("^.*\r([^\r]+)\r*$") or l:gsub("\r+$", "") end
  vim.api.nvim_buf_set_lines(out, -2, -1, false, lines)
  vim.api.nvim_win_set_cursor(vim.fn.bufwinid(out), { vim.api.nvim_buf_line_count(out), 0 })
end
local function send(code)              -- the kernel of the buffer's filetype, started on first use
  api.kernel.start({ language = vim.bo.filetype }, function(err, kernel)
    if err then return show("error: " .. err) end
    kernel:execute(code, { on_output = function(o) show(api.output_text(o, { keep_cr = true }), o.name) end,
      on_done = function(e) show(e and "error: " .. e or "") end })   -- on_done also ends a line left open
  end)
end
vim.keymap.set("n", "<leader>sl", function() send(vim.api.nvim_get_current_line()) end, { desc = "Send line" })
vim.keymap.set("x", "<leader>ss", function()
  send(table.concat(vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() }), "\n"))
  vim.cmd("normal! \27")               -- leave visual mode
end, { desc = "Send selection" })
vim.keymap.set("n", "<leader>sc", function()
  local top, bot = vim.fn.search("^# %%", "bcnW"), vim.fn.search("^# %%", "nW")
  send(table.concat(vim.api.nvim_buf_get_lines(0, top, bot > 0 and bot - 1 or -1, false), "\n"))
end, { desc = "Send # %% cell" })
```

## What each key does

| key | mode | sends |
|---|---|---|
| `<leader>sl` | normal | the current line |
| `<leader>ss` | visual | the selection, characterwise, linewise or blockwise; visual mode ends |
| `<leader>sc` | normal | the cell around the cursor: the lines after the `# %%` marker at or above the cursor, up to the line before the next marker. With no marker above it starts at the first line, with none below it ends at the last. A cursor on a marker line sends the cell under that marker |

The first send opens a scratch buffer in a split below the window, ten lines high, and every output is added to it as it arrives, the way a terminal shows it. What the code prints goes on from where the last print stopped, so a line printed in parts comes out as one line and a blank line stays, and a carriage return starts its line over, so a progress bar (tqdm, or a counter printed with `end="\r"`) keeps one line, in its latest state. As in a notebook, stdout and stderr do not share a line: text from the other one starts a new line, so a print that comes between two refreshes of a tqdm bar (which writes to stderr) gets a line of its own. The value of a last expression, a display and a traceback each go on lines of their own, and a run that stops inside a line ends it, so the next send starts on a new line. Like a terminal's cursor, the empty line at the end is where the next output goes. `error: <reason>` is added on a line of its own when no kernel can start (a filetype with no kernel, a backend that is gone) or a run does not complete (the kernel died, was restarted or was stopped). Close the window and the next send opens it again on the same buffer, with everything printed so far. The script buffer is never changed: it gets no extmark and no virtual text and is never marked modified.

The first send also starts the kernel, named by the buffer's filetype, and later sends reuse it, so a variable set by one send is there for the next. If a notebook of the same language is open and its kernel runs, the sends go to that kernel instead of one of their own, the same one its cells run on: the notebooks shown in the current tab come first, then the one used last. What a script runs there is not a cell: no cell shows it, none runs or changes its count, and the notebook is not modified. jupynvim itself never sends a selection from inside a notebook cell: a notebook's cells run whole, with the notebook's own keys. The three maps above are global, so they also work in a notebook buffer; to keep them to script files, set them from a `FileType` autocmd for the filetypes you use, with `buffer = args.buf`.

## Choosing the kernel

The recipe asks for `{ language = vim.bo.filetype }`. Any option of `kernel.start` in [api.md](api.md) can take its place:

- One notebook: `{ notebook = "/path/to/analysis.ipynb" }`, or the notebook's buffer number, or `0` for the buffer in the current window. The script then always runs on that notebook's kernel, in its namespace, and says `error: no open notebook: <path>` while the notebook is not open. `0` means the buffer of the current window, so it works only from the notebook's own window: a script names the notebook's buffer number or its path.
- A kernel of its own: `new = true` always starts a kernel and never reuses or shares one, so a script that wants one for itself starts it once, keeps the handle and sends to it: `api.kernel.start({ language = "python", new = true }, function(err, k) mine = k end)`, then `mine:execute(code, { on_output = ... })` in `send`. `kernel:shutdown()` stops it, and `kernel:restart()` gives a fresh namespace.
- A named kernelspec or another directory: `kernelspec = "python3"` or `kernelspec = "julia-1.12"`, and `cwd = "~/project"`.

The rest of the API works the same way from a script: `kernel:interrupt()` ends a run that never finishes, `kernel:complete()` and `kernel:inspect()` ask the kernel, and `kernel:on("status", ...)` follows its state.

## Julia and R

A `.jl` file has the filetype `julia`, so the three keys reach a Julia kernel with no change: the `julia` kernelspec, or a `julia-<version>` one such as `julia-1.12` (IJulia). An `.R` file has the filetype `r` and reaches the `ir` kernelspec (IRkernel). Both languages use `#` for comments, so `# %%` markers work in them as well. A filetype with no kernel on the machine shows `error: no kernelspec found for '<filetype>'` in the scratch buffer.

## Remote buffers

A buffer named `jupynvim://<alias>/<path>`, opened from the remote explorer, belongs to the remote `<alias>`: the recipe starts its kernel there, in the directory of the file, and the code sees that machine's files. `backend = "<alias>"` does the same from any buffer. A remote whose `jupynvim-core` is older than the plugin has no kernel API and shows `error: the backend <alias> has no kernel API ...`: update `jupynvim-core` there.

## See also

- [api.md](api.md): the kernel API, with its version, options, events and outputs.
- [PROTOCOL.md](PROTOCOL.md): the backend's wire protocol, generated from its source, for a client that is not Lua.
