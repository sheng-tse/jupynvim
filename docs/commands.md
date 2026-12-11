# Commands

Most of these have a key as well, listed in the [README](../README.md#keymaps). `[...]` marks something you can leave out.

## Notebooks and cells

| Command | What it does |
|---|---|
| `:JupynvimOpen <path>` | Open a notebook, or make a new one. `:edit` opens notebooks too |
| `:JupynvimRunCell` | Run the cell under the cursor |
| `:JupynvimRunAll` | Run every code cell in order |
| `:JupynvimClearCellOutput` | Clear the output of the current cell |
| `:JupynvimClearOutputs` | Clear the output of every code cell |

## Kernels

A kernel is the program that runs your code.

| Command | What it does |
|---|---|
| `:JupynvimKernel` | Pick a kernel from the installed ones |
| `:JupynvimRestart` | Restart the kernel |

## Images

| Command | What it does |
|---|---|
| `:JupynvimSaveImage [path]` | Save the current cell's image to a file, in the format it has |
| `:JupynvimDeleteImage` | Delete an image from a Markdown cell |
| `:JupynvimPauseAnimations` | Pause every animated image, or let them play again |
| `:JupynvimImageMode {placeholder\|kitty\|text}` | Change how images are drawn until you quit. [Images](images.md#how-images-are-drawn) explains the three ways |

## Remote computers

An alias is the short name you gave a computer in your setup. See [Remote notebooks](remote.md).

| Command | What it does |
|---|---|
| `:JupynvimConnect [alias]` | Connect to a computer. Without a name you pick from a list. `user@host` works too |
| `:JupynvimOpenRemote <alias>:<path>` | Open a notebook or any other file there. `~`, `~/path` and relative paths start at your home folder on that computer. For another user's home, give the whole path |
| `:JupynvimEdit <alias>:<path>` | The same, as a shorter way to `:edit` a remote file |
| `:JupynvimExplorer` | Browse the files there |
| `:JupynvimTerm` | Open or close a terminal there, or here when you aren't connected |
| `:JupynvimGrep <alias> <pattern> [path]` | Search files there with ripgrep and fill the quickfix list |
| `:JupynvimRemoteCd <path>` | Change the folder you work in there |
| `:JupynvimUseJob <alias> [jobid]` | Run kernels inside a job of the Slurm scheduler. Without a job number, go back to running them outside of one |
| `:JupynvimUseLocal` | Point the file browser, terminal and search keys back at your own computer |
| `:JupynvimDisconnect [alias]` | End the connection |

## When something goes wrong

| Command | What it does |
|---|---|
| `:checkhealth jupynvim` | Check the whole setup and say how to fix what is wrong |
| `:JupynvimRecover` | Start the backend again, the helper program that talks to your kernels, and reconnect the notebooks that lost it. Unsaved edits and outputs are kept |
| `:JupynvimReset` | Close every notebook and read it from disk again. Save first, or your unsaved edits are lost |
| `:JupynvimInstall` | Download the helper programs again, or build them when there is no download for your computer |
| `:JupynvimPalette` | List the colors jupynvim uses and where each one comes from |
| `:JupynvimWeb {status\|stop\|install}` | Show or stop the helper that draws [web pages in outputs](web-engine.md), or download a browser for it |

## For developers

These are useful in a bug report, or when you work on jupynvim itself.

| Command | What it does |
|---|---|
| `:JupynvimDebug` | Print what jupynvim knows about the current notebook and cell |
| `:JupynvimRenderStats` | Show how often the notebook and its images were drawn since the last call, how much was sent to the terminal and how images are sent, then start counting again |
| `:JupynvimRpcStats` | Count the messages to and from the backend since the last call, then start counting again |
| `:JupynvimLspStatus` | Show how the language server for a remote plain file was started |
| `:JupynvimLspRetry [alias]` | Try again to start language servers for remote plain files |
| `:JupynvimCrossBuild` | Build the backend for Linux computers from your own checkout |
