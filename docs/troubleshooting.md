# Troubleshooting

Start with `:checkhealth jupynvim`. It checks every part of your setup, and for each problem it says what to do.

If a message went by too fast, `:messages` shows it again.

## Installing

**The message says that a download was refused.** jupynvim checks that each download is the file this project published, and won't use one it can't check. That check needs `ssh-keygen` from OpenSSH 8.1 or newer. `:checkhealth jupynvim` says which part failed, and [What jupynvim downloads](downloads.md#what-the-messages-mean) explains every message.

**There is no ready-made backend for my computer.** The backend is the helper program that reads notebooks and talks to kernels. Install [Rust](https://rustup.rs) and run `:JupynvimInstall`, which builds it for you.

**My computer can't reach GitHub.** See [Installation](installation.md#computers-that-cant-reach-github).

## Kernels

A kernel is the program that runs your code.

**The kernel I want isn't in the list.** Run `jupyter kernelspec list` in a terminal. If the kernel is missing there too, install it as shown in the [README](../README.md#requirements). For a Python project with a `.venv`, install `ipykernel` in that environment, and jupynvim finds it without the list.

**`import` can't find a package that I installed.** The notebook is using another Python. Press `<leader>nK` and pick the kernel of the environment that has the package.

**The kernel doesn't start.** jupynvim waits five minutes and then gives up. The first start of Julia can take longer, because it prepares its packages. Run `julia -e 'using IJulia'` once in a terminal and try again. [Logs and other files](logs-and-files.md#kernels-that-fail-to-start) covers kernels that are started by a script of your own.

## Images

**Images are colored blocks.** Either your terminal can't show real images, or tmux holds them back. Ghostty 1.3 or newer and kitty can show them. In tmux, add `set -g allow-passthrough on` to your `tmux.conf`. See [Images](images.md).

**There are stray characters on the screen while a GIF plays.** This happens on Neovim 0.11. Run `:JupynvimPauseAnimations` and then `:mode`. Neovim 0.12 doesn't have the problem.

**An image shows as a line that says it needs libjupynvim.** That is the library that draws images, and it isn't installed. Run `:JupynvimInstall`, then restart Neovim.

## Keys

**`Shift+Enter` or `Ctrl+Enter` does nothing.** Many terminals send them as a plain `Enter`. Use `<leader>nr` to run a cell, or give `run_advance` and `run_stay` [other keys](../README.md#change-a-key).

**A key does something else in notebooks.** `:verbose nmap <key>` shows who set it. To change or remove one of jupynvim's keys, see [Keymaps](../README.md#keymaps).

## Completion and diagnostics

See [Language servers](language-servers.md#troubleshooting).

## The backend stopped

When the backend crashes, jupynvim starts it again at once and reconnects your notebooks. Your unsaved edits and outputs stay. The kernel starts over, so its variables are gone, and a line at the top of the window says so.

After three crashes in a minute, jupynvim stops trying. Run `:JupynvimRecover` to start it again. `:w` saves your notebook all the while.

For a notebook on another computer, the connection may be gone. Run `:JupynvimConnect <alias>` first, where the alias is the name you gave that computer.

[How jupynvim works](architecture.md#when-the-backend-stops) describes every case.

## Known limits

- Real images need Ghostty or kitty. Other terminals get colored blocks.
- Widgets are drawn as text, and you can't click or drag them yet.
- A remote notebook uses the language servers on your own machine, which can't see the packages on the remote. Completion and hover from the kernel work fully.
- On Neovim 0.11, images can leave stray characters on the screen on rare occasions.
- A Neovim built without LuaJIT, or one on Alpine Linux, shows only PNG images.

## Report a bug

Open an [issue](https://github.com/sheng-tse/jupynvim/issues/new/choose). The form asks for what helps most: the steps, your versions, and the output of `:checkhealth jupynvim`. If it's about something that stopped or crashed, add the end of the logs, which are described in [Logs and other files](logs-and-files.md). Remove anything private first.
