# Remote notebooks

You can open a notebook that lives on another computer, such as a lab server or a cluster. Neovim runs on your machine, so typing stays fast. The notebook's file, its kernel, terminals and searches are on the other computer.

All you need is an SSH login. It works on clusters that block SFTP and incoming connections, and it needs nothing installed there by hand except a Jupyter kernel.

Words this page uses:

- The **remote** is the other computer. It has to run Linux, or you have to build jupynvim's helper for it yourself.
- An **alias** is a short name you choose for a remote.
- The **backend** is jupynvim's helper program, `jupynvim-core`, which reads notebooks and talks to kernels. For a remote notebook it runs on the remote, and jupynvim puts it there for you.

## Set it up

Add the remote to your options, under the alias you want to use:

```lua
require("jupynvim").setup({
  remote = {
    cluster = {                              -- the alias
      host = "user@cluster.example.edu",     -- or a Host from ~/.ssh/config
    },
  },
})
```

That is enough for most computers. These settings go next to `host` when you need them:

```lua
    cluster = {
      host = "user@cluster.example.edu",
      core_path = "~/.local/bin/jupynvim-core",   -- where the backend is put, this is the default
      ssh_args = { "-J", "jumpbox" },             -- more options for ssh, here a computer to go through
      setup_cmd = "module load anaconda3",        -- a shell command to run there before the backend starts
      -- dev_core = true,  -- upload your own build, not the signed release
      -- local_core = "~/builds/jupynvim-core",   -- or upload the file at this path
    },
```

## Connect and open a notebook

```vim
:JupynvimConnect cluster
:JupynvimOpenRemote cluster:~/work/train.ipynb
```

`:JupynvimConnect` opens a small terminal where you log in with your password or code. Once you're in, it closes by itself. The connection stays open when you quit Neovim, so you don't log in again each time.

Without an alias, `:JupynvimConnect` shows a list to pick from, which includes the hosts in your `~/.ssh/config`. It also takes a plain `user@host`.

The first time, jupynvim copies the backend to the remote, a download of about 5 MB. It does that again when a new version of the plugin needs a new one.

## Work there

While you're connected, some of your usual keys act on the remote:

| Key | What it does |
|---|---|
| `<leader>e` | Browse the files of the project you're in |
| `<leader>E` | Browse the current folder on the remote. `:JupynvimRemoteCd <path>` changes it |
| `<leader>ff` `<leader><space>` | Find a file |
| `<leader>/` `<leader>sg` | Search in files |
| `<C-/>` | Open or close a terminal at the bottom |
| `<leader>tr` | Open or close a second terminal on the right |

In a terminal, Ctrl with an arrow key changes its size. In normal mode, `H`, `J`, `K` and `L` do too.

When you disconnect, your own mappings for these keys come back exactly as they were. The [configuration guide](configuration.md) shows how to choose other keys or turn this off.

You can have several remotes and your own notebooks open at once. Each notebook keeps talking to the computer it came from. `:JupynvimUseLocal` points the keys above back at your machine without disconnecting, and `:JupynvimDisconnect` ends the connection.

A notebook can be open from one place at a time. To open the same path from another computer, close it first with `:bwipeout`.

## Clusters that use Slurm

Slurm is a scheduler that many clusters use to share their machines. You ask it for a job, and your code should run inside that job, not on the computer you logged in to.

Start a job as you normally do, then give jupynvim its number:

```vim
:JupynvimUseJob cluster 4096
```

jupynvim then starts its backend inside that job, and your kernels run there with it. Kernels that were already running on that remote end, so do this before you start working. When the job ends, start a new one and run the command again with the new number. Without a number, the command goes back to the login computer.

## If the connection drops

Your edits are safe, because Neovim has them. Run `:JupynvimConnect cluster`. If the notebook doesn't come back by itself, run `:JupynvimRecover`.

`:w` still works while the backend on the remote is down, as long as the remote answers. When it doesn't, jupynvim saves a copy on your machine, tells you where it is, and keeps the notebook marked as modified.

## What doesn't work yet

A remote notebook uses the language servers on your machine, and they can't see the packages installed on the remote. Completion and hover from the kernel do work fully, since they come from the remote itself. See [Language servers](language-servers.md#remote-notebooks).

## Or run Neovim on the server

You can also log in with SSH and run Neovim itself there, with jupynvim installed on the server like on any other computer. No extra setup is needed. Images show in Ghostty and kitty over SSH. In tmux they need `set -g allow-passthrough on`. Over mosh they show as colored blocks, because mosh can't carry images.

## More detail

[Remote details](remote-details.md) explains how the backend is copied and checked, what each message means, the rules for `core_path`, and what happens when something on the remote ends.
