<div align="center">

# jupynvim

**Open, edit and run Jupyter notebooks inside Neovim.**

[![release](https://img.shields.io/github/v/release/sheng-tse/jupynvim?label=release&labelColor=24292f&color=F58426)](https://github.com/sheng-tse/jupynvim/releases) [![downloads](https://img.shields.io/github/downloads/sheng-tse/jupynvim/total?labelColor=24292f&color=006BB6)](https://github.com/sheng-tse/jupynvim/releases) [![license](https://img.shields.io/badge/license-MIT-006BB6?labelColor=24292f)](LICENSE) [![Neovim](https://img.shields.io/badge/Neovim-0.11%2B-006BB6?logo=neovim&logoColor=57A143&labelColor=24292f)](https://neovim.io)

[Requirements](#requirements) · [Install](#install) · [Quick start](#quick-start) · [Keymaps](#keymaps) · [Configuration](#configuration) · [Guides](#guides) · [Troubleshooting](#troubleshooting)

</div>

https://github.com/user-attachments/assets/2a3fbd17-561d-4c37-b856-a912944f88f8

Open an `.ipynb` file and you see a notebook, with a border around each cell and its output underneath. You move and edit with the Vim keys you know, and your plugins and colorscheme keep working.

- **Run code in any language Jupyter supports**, such as Python, Julia and R. A `.venv` in your project is found and used on its own.
- **See plots and images in the editor**, right under the cell that made them. Animated GIFs play.
- **Keep your language servers.** Completion, hover, diagnostics, rename and format on save work across all the cells of a notebook.
- **Work on another computer.** Open a notebook on a server over SSH, with Neovim running on your machine and the code running there.
- **Share the file with anyone.** It stays a normal `.ipynb` that opens in JupyterLab and VS Code.

## Requirements

- **Neovim 0.11 or newer.** 0.12 is better if you work with many images.
- **macOS or Linux.** You also need `curl` and `ssh-keygen`, which most systems already have. On an Intel Mac you need [Rust](https://rustup.rs) too, because part of jupynvim is built on your machine there.
- **[Ghostty](https://ghostty.org) 1.3 or newer, or [kitty](https://sw.kovidgoyal.net/kitty/), for sharp images.** Any other terminal works as well, but shows images as colored blocks.
- **A Jupyter kernel for each language you use.** A kernel is the program that runs your code. Install the ones you need:

```sh
# Python, in the environment your notebook should use
pip install ipykernel

# Julia
julia -e 'using Pkg; Pkg.add("IJulia")'

# R
R -e 'install.packages("IRkernel"); IRkernel::installspec()'
```

If you use tmux, add this line to your `tmux.conf` so that it lets images through to the terminal:

```tmux
set -g allow-passthrough on
```

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "sheng-tse/jupynvim",
  build = function(plugin)
    dofile(plugin.dir .. "/lua/jupynvim/install.lua").run(plugin)
  end,
  opts = {},
}
```

With `vim.pack`, which comes with Neovim 0.12:

```lua
vim.pack.add({
  { src = "https://github.com/sheng-tse/jupynvim", version = vim.version.range("*") },
})
require("jupynvim").setup({})
```

Then restart Neovim and run `:checkhealth jupynvim`, which tells you if anything is missing. The [installation guide](docs/installation.md) covers mini.deps, manual installs and computers that can't reach GitHub.

## Quick start

1. Open a notebook with `:edit analysis.ipynb`, or make a new one with `:JupynvimOpen new.ipynb`. Its kernel starts on its own.
2. You start in **command mode**, where keys act on whole cells. Press `j` and `k` to move between cells.
3. Press `Enter` to go into the selected cell. This is **edit mode**, which is plain Vim inside that cell, so press `i` and type some code.
4. Press `Shift+Enter` to run it. The output appears below the cell, and you move on to the next one. At the end of the notebook, you get a new cell to type in.
5. Press `Esc` to go from edit mode back to command mode. There, `b` adds a cell below and `dd` deletes one.
6. Save with `:w`.

To run the notebook with another kernel, press `<leader>nK` and pick one from the list.

## Keymaps

These keys exist only in notebooks, so they don't touch the rest of your setup.

### In command mode

| Key | What it does |
|---|---|
| `j` `k` | Select the next or previous cell |
| `gg` `G` | Select the first or last cell |
| `<CR>` or `i` | Edit the selected cell |
| `a` `b` | Add a cell above or below |
| `dd` `yy` | Cut or copy the cell |
| `p` `P` | Paste a cell below or above |
| `u` `<C-r>` | Undo or redo the last cell you added, deleted, pasted or moved |

In edit mode, `<Esc>` takes you back to command mode. These keys are fixed.

### In both modes

You can change every key in this table. The action is the name to use in the `keymaps` option.

| Action | Default key | What it does |
|---|---|---|
| `run_advance` | `<S-CR>` | Run the cell and go to the next one. Also works while typing |
| `run_advance_alt` | `<leader>nr` | The same, for terminals that can't send `Shift+Enter` |
| `run_stay` | `<C-CR>` | Run the cell and stay on it. Also works while typing |
| `run_all` | `<leader>nR` | Run every cell |
| `run_above` | `<leader>nA` | Run all cells above |
| `run_below` | `<leader>nB` | Run all cells below |
| `add_above` | `<leader>na` | Add a cell above |
| `add_below` | `<leader>nb` | Add a cell below |
| `delete_cell` | `<leader>nd` | Delete the cell |
| `move_up` | `<leader>nk` | Move the cell up |
| `move_down` | `<leader>nj` | Move the cell down |
| `to_markdown` | `<leader>nm` | Turn the cell into a Markdown cell |
| `to_code` | `<leader>ny` | Turn the cell into a code cell |
| `next_cell` | `]c` | Go to the next cell |
| `prev_cell` | `[c` | Go to the previous cell |
| `next_image` | `]i` | Go to the next cell with an image |
| `prev_image` | `[i` | Go to the previous cell with an image |
| `enter_output_dn` | `<C-j>` | While editing, move from the code down into its output |
| `enter_output_up` | `<C-k>` | While editing, move from the output back up to the code |
| `expand_output` | `<leader>no` | Show all of a long output, or shorten it again |
| `limit_output` | `<leader>nl` | Choose how many lines of this output to show |
| `hide_output` | `<leader>nO` | Hide the output, or show it again |
| `clear_output` | `<leader>nc` | Clear the cell's output |
| `clear_all` | `<leader>nC` | Clear every output |
| `save_image` | `<leader>nI` | Save the cell's image to a file |
| `delete_image` | `<leader>nD` | Delete an image from a Markdown cell |
| `open_link` | `gx` | Open the link under the cursor |
| `pick_kernel` | `<leader>nK` | Pick a kernel |
| `start_kernel` | `<leader>ns` | Start the kernel |
| `stop_kernel` | `<leader>nS` | Stop the kernel |
| `interrupt_kernel` | `<leader>ni` | Interrupt the code that is running |
| `restart_kernel` | `<leader>nx` | Restart the kernel |
| `refresh` | `<leader>nL` | Draw the notebook again |

### Change a key

```lua
require("jupynvim").setup({
  keymaps = {
    run_all = "<leader>ra",                              -- use another key
    run_stay = { lhs = "<C-s>", mode = { "n", "i" } },   -- choose the modes too
    move_up = false,                                     -- no key for this action
  },
})
```

To start with none of these keys, set `disable_default_keymaps = true`. Only the actions you list in `keymaps` then get a key.

## Configuration

jupynvim works without any options. These are the ones people change most, shown with their defaults:

```lua
require("jupynvim").setup({
  auto_venv = true,         -- run Python with the .venv found next to the notebook or above it
  max_output_lines = 500,   -- shorten longer outputs on screen, the file keeps every line
  image_rows = nil,         -- tallest an image may be, in screen lines
  image_cols = nil,         -- widest an image may be, in screen columns
  lsp_blocklist = {},       -- language servers to keep out of notebooks, such as { "ruff" }
  keymaps = {},             -- your own keys, see above
  remote = {},              -- computers to open notebooks on, see the remote guide
})
```

With lazy.nvim, put the same options in `opts = { ... }`. The [configuration guide](docs/configuration.md) lists every option.

## Guides

| Guide | What it helps you with |
|---|---|
| [Installation](docs/installation.md) | Other plugin managers, other platforms, offline installs |
| [Working in a notebook](docs/notebooks.md) | Running cells, long outputs, Markdown cells, kernels, widgets |
| [Commands](docs/commands.md) | Every `:Jupynvim` command |
| [Configuration](docs/configuration.md) | Every option and its default |
| [Images](docs/images.md) | Supported formats, image size, tmux, other terminals |
| [Remote notebooks](docs/remote.md) | Notebooks on a server or a cluster over SSH |
| [Language servers](docs/language-servers.md) | Setting up completion, diagnostics and formatting |
| [Colors](docs/colors.md) | How colors follow your colorscheme, and how to change them |
| [Web pages in outputs](docs/web-engine.md) | Outputs that need a real browser to draw them |
| [Running code from scripts](docs/scripts.md) | Sending lines of a `.py`, `.jl` or `.R` file to a kernel |

For the curious and for plugin authors, there is [how jupynvim works](docs/architecture.md), [what it downloads and how that is checked](docs/downloads.md), the [Lua API](docs/api.md), and the [messages](docs/PROTOCOL.md) its two halves send each other.

## Troubleshooting

Start with `:checkhealth jupynvim`. It checks your setup and says how to fix what it finds.

| What you see | What to do |
|---|---|
| Images are colored blocks inside tmux | Add `set -g allow-passthrough on` to your `tmux.conf`, and run `tmux set -g allow-passthrough on` to turn it on right away |
| Images are colored blocks everywhere | Your terminal can't show the images jupynvim sends. Use Ghostty or kitty |
| `Shift+Enter` does nothing | Your terminal sends it as a plain `Enter`. Use `<leader>nr` |
| The kernel you want isn't in the list | Run `jupyter kernelspec list`. If it isn't there either, install it as shown in [Requirements](#requirements) |
| A message says the backend keeps crashing or isn't running | The backend is the helper program that talks to your kernels. Run `:JupynvimRecover` to start it again. Your edits and outputs are kept |

The [troubleshooting guide](docs/troubleshooting.md) has more, along with the log files and the known limits.

## Getting help

Ask questions in [Discussions](https://github.com/sheng-tse/jupynvim/discussions). Report bugs and share ideas in [Issues](https://github.com/sheng-tse/jupynvim/issues). For a security problem, please follow [SECURITY.md](SECURITY.md) instead of opening an issue.

## Contributing

Bug reports, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to set up the project and run its tests, and everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md).

## Thanks

[Magma](https://github.com/dccsillag/magma-nvim) and [molten-nvim](https://github.com/benlubas/molten-nvim) showed that working with Jupyter in Neovim is worth doing well. The Jupyter team wrote excellent [documentation](https://jupyter-client.readthedocs.io/en/stable/messaging.html) of how kernels talk, and kitty and Ghostty made it possible to show real images in a terminal.

## License

[MIT](LICENSE)
