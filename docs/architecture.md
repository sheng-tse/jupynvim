# How jupynvim works

This page is for people who want to know what happens inside, or who want to change it. You don't need it to use jupynvim.

Words this page uses:

- The **frontend** is the Lua part, which runs in Neovim and draws the notebook. The **backend** is `jupynvim-core`, a separate program written in Rust that reads notebook files and talks to kernels. The **library** is `libjupynvim`, Rust code that Neovim loads into itself.
- A **kernel** is the program that runs a notebook's code. Programs talk to it in the **Jupyter wire protocol**, a set of messages sent over **ZMQ**, a messaging library, and signed with **HMAC-SHA256**, so that nobody else can slip one in.
- **msgpack-RPC** is how the frontend and the backend talk: small binary messages that call a function on the other side. **stdio** is the input and output that every program has.
- **nbformat** is the official description of the `.ipynb` format.
- **FFI** is the part of LuaJIT that lets Lua call a library such as ours.
- An **escape** is a run of characters that a program writes to the terminal as a command, here to show an image.

## The parts

```
  Neovim (Lua frontend)  <-- FFI -->  libjupynvim (Rust, inside Neovim,
           |                          worker threads)
           |  msgpack-rpc over stdio
           v
  jupynvim-core (Rust backend)
           |
           |  ZMQ + HMAC-SHA256, Jupyter wire protocol
           v
         ipykernel
```

`libjupynvim` makes the Kitty graphics escapes for inline images (it decodes the image, resizes it to the pixels it will cover, and wraps the escapes for tmux when needed), and the Lua frontend hands them to Neovim's UI with `nvim_ui_send` (Neovim 0.12+), which writes them to the terminal between its own screen updates; the backend does not write to the terminal then. Neovim 0.11 has no such call; there the escapes go out on Neovim's stderr channel, or from the backend when Neovim's stderr is not a terminal.

The Lua side hijacks `*.ipynb` via `BufReadCmd`, renders cells with virtual-line borders, asks the library to prepare each image when its cell is in or near a window, writes what comes back to the terminal, drives animations on a `vim.uv` timer that changes a highlight group's colour, and owns keymaps and commands.

The Rust backend runs one async task per ZMQ socket so `send` and `recv` don't conflict, HMAC-SHA256 signs every message, parses and serializes `.ipynb` (nbformat v4) preserving unknown fields, routes iopub events to cells via `parent_msg_id`, and opens a notebook with each image output as a stand-in (its size and a reference) in place of its bytes, which it sends when the editor asks for them (`output_bytes`).

Rust computes and Lua paints. `libjupynvim` is a Rust library that Neovim loads into its own process through LuaJIT's FFI. Heavy work runs on its worker threads; queuing a job takes no lock unless a parked worker has to be woken, so the UI thread does not wait for workers that are busy. A finished batch writes one byte to a pipe that Neovim's event loop watches, so results reach Lua on the main loop as soon as they are ready, with no timer. Documents are passed by pointer rather than copied, and large results are read in place instead of being decoded on the UI thread, which is left to paint.

The library is optional. Without it only PNG images show and colors don't follow your colorscheme, but the rest of the editor works the same.

## A notebook is one buffer

A jupynvim buffer is one Neovim buffer per `.ipynb` file. Cells are line ranges separated by an invisible marker, `# %%[jupynvim:cell-sep]`, concealed at runtime. Cell type, execution count, and outputs live as state on the notebook object. The buffer text contains only what you'd type as the cell's source.

Cells aren't floating windows or scratch buffers. Splits, marks, motions, and search all work like a normal buffer. The visual block comes from extmark virtual text (the top and bottom borders and the blank row inside the frame), the statuscolumn (the left border) and a decoration provider (the right border), not from separate windows. A row no mark can reach, such as ghost text that runs over two row ends, gets a one-cell float over its last cell for as long as it is on screen.

The Rust backend (`jupynvim-core`) owns the Jupyter connection. One runs on this machine for every local notebook, and one on each connected remote for that remote's notebooks. Kernel events flow back as msgpack-RPC notifications which the Lua side maps to cells.

## Opening a notebook

When you open a notebook, jupynvim reads the file via the backend (round-tripping unknown nbformat fields), creates a buffer with `buftype=acwrite` so `:w` routes through our `BufWriteCmd`, auto-starts the kernel from the notebook's `kernelspec.name`, and manually attaches LSP. Neovim's built-in `vim.lsp.enable` callback bails on non-empty `buftype`, so jupynvim replicates the FileType callback's logic without that guard and hands each server the kernel's environment, so import resolution matches the env you'll actually run ([Language servers](language-servers.md)).

## Streaming output

The backend collects what a running cell prints and passes it on every 16 ms, and a notebook is drawn at most about 30 times a second. The time it takes to read and build an output grows in step with its size, so a large image or a long training log doesn't stall the editor.

## On a remote computer

When connected to a remote, the same picture splits across the link. Neovim and the Lua frontend stay local; only `jupynvim-core` runs on the remote, spawned over `ssh` with msgpack-RPC tunneled through its stdio.

```
  Neovim + Lua frontend (local)
           |
           |  msgpack-rpc over ssh stdio (one multiplexed connection)
           v
  jupynvim-core (remote)  ->  ZMQ  ->  ipykernel (remote)
```

Files are read and written through the backend over the same channel (`jupynvim://<alias>/<path>`). Images are drawn on this side by the local library, from bytes that cross the link once, when their cell nears a window; the terminal is local, so it reads them from shared memory.

## Language servers

No language server ever sees a notebook buffer's own rows, which hold cell source next to separators, outputs and Markdown. Each server is told the notebook in the form it understands. A server without notebook support gets a code view: a document with the buffer's rows, in which everything that is not the source of a code cell is blank, and the IPython lines a parser cannot read (`%magic`, `!shell`, `obj?`) are blank, so a sentence in a Markdown cell cannot become a syntax error.

The view is sent again only when code changes: outputs drawn since (a cell that prints) send the server nothing, so it keeps the rows of the last change of code, and every row between it and the notebook is moved between those rows and the rows now.

A server whose `notebookDocumentSync` names the notebook (Astral's `ty`, ruff) gets the LSP notebook protocol with one document per code cell, in document order; its positions and answers move between the cell and the buffer row.

Whatever a server says, in a request about the notebook or about another file, is placed on the notebook's rows, and what cannot be placed exactly is left out. Julia's and R's servers read only `.jl` and `.R` names, so each is shown the code view as `<notebook>.ipynb.jl` or `<notebook>.ipynb.R` next to the notebook, and nothing it says carries that name back.

A server starts in the notebook's own project, with the kernel's environment: the interpreter for the Python servers, the project and `JULIA_LOAD_PATH` for Julia, the library paths for R. It attaches at the open or as soon as it is enabled, and edits it makes (rename, code actions) apply in cell command mode and change code rows only: a whole-text result (a formatter's, conform's, a language server's formatting) is written back to each cell by anchors it carries, or not applied at all with one warning, never placed by a guess. `:w` fires `BufWritePre` and `BufWritePost` as a file write does, with the hooks of your setup limited to the code rows. A notebook has one client per server. [Language servers](language-servers.md) has the details, the table of the seven servers, how each is installed and set up, and what to check when one does not behave.

Treesitter is also restricted to code-cell byte ranges via `set_included_regions`. Same problem space, different fix point.

Kernel completion and hover come from a second, virtual LSP. A Lua-defined `vim.lsp.start` config forwards `textDocument/completion` and `textDocument/hover` to the running kernel over msgpack-RPC, so standard LSP clients see kernel matches and docstrings as plain LSP results.

## When the backend stops

If the backend process exits unexpectedly, jupynvim starts a new one at once and reattaches every open notebook from the editor's copy. Unsaved edits and outputs stay, the kernel restarts (its variables are gone), and a line at the top of the window says so, in the `JupynvimRestartNotice` highlight group, which links to the palette's warn color (`WarningMsg` without the library or with `termguicolors` off).

`:w` always saves, even while the backend is down or a local one stops answering. With a remote notebook's backend down and its host answering, `:w` writes the file on the remote itself over ssh (one channel, never a password prompt, through the login host even when a Slurm job is set), keeping the file's own form, its mode and its links. When the host does not answer, it makes a local recovery copy, whose path the message names, and the buffer stays modified.

A write that failed stops the rest of the command line or mapping that asked for it, as any failed write does, so `:w | q!` keeps the notebook and its edits; a write-all (`:wa`) still writes the other buffers first, an autosave or a timer that writes it is not stopped by it, and a save mapping pressed in Insert mode leaves you in Insert mode; asked from Insert, Replace, Visual or Select mode, its line waits for a key under Neovim's prompt, as a failed write of a plain file does.

A kernel you stop while the backend restarts stays stopped, and a kernel you start or pick then is the one that runs; a cell you run after that stop or start runs on that kernel, or says no kernel is started. An interrupt made while the kernel restarts cancels the runs still waiting for it (the cells go idle at once and nothing is said); a cell you run after it runs, and a plain start made then leaves the restarted kernel alone.

When the backend gives no answer to the kernel's start for 330 seconds, the line at the top of the window says so and `:JupynvimRecover` restarts the backend. An `:e!` that cannot read the notebook again leaves it as it was. When it is the file that cannot be read (a bad merge, say), `:w` leaves that file alone and `:w!` writes over it. After three crashes within a minute, or when the backend cannot start, jupynvim stops restarting it, and `:JupynvimRecover` tries again. When the connection to a remote machine is gone, run `:JupynvimConnect <alias>` first. When the Slurm job a backend ran in has ended, run `:JupynvimUseJob <alias> <jobid>` with a new job first.

One local backend serves every local notebook, and each remote has one backend for its notebooks. `:JupynvimReset` reopens every notebook on its own backend, which restarts its kernel. When a backend is lost, jupynvim restarts it at once and reattaches its notebooks with their unsaved edits and outputs (their kernels restart). `:JupynvimRecover` does the same once the automatic restarts have stopped. It leaves a running backend alone, unless that backend gave no answer to a restart's kernel start for 330 seconds: then it stops that backend and starts a new one for every notebook on it. The lines recovery shows (a restart that failed, a restore the backend refused, a backend that did not start, the copy saved for a remote notebook) shorten to fit the message line and each window's top row and keep the command that brings the backend back; the whole line is in `lua.log` while `log_level` is `info` (the default) or `warn`. A write of several notebooks (`:wa`) that leaves more than one of these lines shows one line for all of them: the copies it saved are counted, with the backends that are down, and any other mix shows its first line and how many more are in `lua.log`. A notification plugin that replaces `vim.notify` gets each whole line.
