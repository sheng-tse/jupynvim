# Installation

The [README](../README.md#install) has the short version. This page covers every way to install jupynvim, what it needs, and what it downloads.

## The parts of jupynvim

The plugin itself is Lua, and three helpers written in Rust do the heavy work:

| Helper | File | What it does |
|---|---|---|
| The **backend** | `jupynvim-core` | A small program that reads and saves notebooks and talks to your kernels. Neovim starts it when you open a notebook |
| The **library** | `libjupynvim` | Neovim loads it into itself. It draws images and works out colors |
| The **web helper** | `jupynvim-web` | Draws the few outputs that need a real browser. It starts only when one of those is shown |

They install on their own, and you never start or update them yourself. Each one is ready-made for most computers, which these pages call a **prebuilt**. Where there is no prebuilt, the helper is built on your machine with `cargo`, the tool that comes with [Rust](https://rustup.rs).

## Plugin managers

### lazy.nvim

```lua
{
  "sheng-tse/jupynvim",
  build = function(plugin)
    dofile(plugin.dir .. "/lua/jupynvim/install.lua").run(plugin)
  end,
  opts = {},
}
```

This follows the newest code, which is what these pages describe. To get stable releases only, add `version = "*"`.

### vim.pack

`vim.pack` comes with Neovim 0.12. This follows releases, so the plugin and its backend always match:

```lua
vim.pack.add({
  { src = "https://github.com/sheng-tse/jupynvim", version = vim.version.range("*") },
})
require("jupynvim").setup({})
```

`vim.pack` has no build step, so the first notebook you open downloads the backend that matches the plugin, and an update does it again when the version changes. To install right away instead, put this before `vim.pack.add`:

```lua
vim.api.nvim_create_autocmd("PackChanged", {
  callback = function(ev)
    local d = ev.data
    if d.spec.name == "jupynvim" and (d.kind == "install" or d.kind == "update") then
      dofile(d.path .. "/lua/jupynvim/install.lua").run({ dir = d.path })
    end
  end,
})
```

### mini.deps

With [`mini.deps`](https://github.com/nvim-mini/mini.nvim), set `checkout` to a release, since the backend is matched to the release the plugin came from:

```lua
local function build(p) dofile(p.path .. "/lua/jupynvim/install.lua").run({ dir = p.path }) end
MiniDeps.add({ source = "sheng-tse/jupynvim", checkout = "v0.4.6",
               hooks = { post_install = build, post_checkout = build } })
```

### By hand, or with another manager

Put the plugin anywhere Neovim finds plugins and call `require("jupynvim").setup({})`. Then run `:JupynvimInstall` once, or just open a notebook. `:checkhealth jupynvim` shows what is installed and what is missing.

## What you need

- Neovim 0.11 or newer. 0.12 is recommended, because it writes images in order with the rest of the screen. [Images](images.md#neovim-011) says what can go wrong on 0.11.
- A terminal. [Ghostty](https://ghostty.org) 1.3 or newer and [kitty](https://sw.kovidgoyal.net/kitty/) show real images. Any other terminal shows them as colored blocks, with nothing to install.
- `curl`, which downloads the prebuilts. macOS and most Linux distributions have it. Without it, no prebuilt is used.
- OpenSSH 8.1 or newer, for `ssh-keygen`, which checks that a download is the file this project published. macOS and current Linux distributions have it. Where it is missing or older, as on RHEL 8, its rebuilds and Amazon Linux 2, no prebuilt is used and cargo builds the backend instead, from your plugin manager's build step or `:JupynvimInstall`.
- A Jupyter kernel for each language you use. See [Kernels](#kernels).
- Rust, only where no prebuilt runs.

Prebuilt `jupynvim-core` binaries are made for macOS arm64, Linux x86_64 and Linux arm64. The library and the web helper have one for macOS x86_64 as well. So on an Intel Mac the backend is built with cargo and the other two are downloaded, and on any other system all three are built with cargo.

You can do without the library, for example on a Neovim built without LuaJIT. Then only PNG images show, colors don't follow your colorscheme, and the rest of the editor works the same.

## Kernels

A kernel is the program that runs a notebook's code. jupynvim finds every kernel that `jupyter kernelspec list` shows.

```bash
# Python (one per env you want to use)
pip install ipykernel

# Julia
julia -e 'using Pkg; Pkg.add("IJulia")'

# R
R -e 'install.packages("IRkernel"); IRkernel::installspec()'
```

Widgets, such as sliders and progress bars, need ipywidgets 8 in the same environment as `ipykernel`:

```bash
pip install "ipywidgets>=8,<9"
```

Completion and hover work as soon as the kernel runs, because jupynvim asks the kernel itself. If you also want a language server, install it as you would for any other file, for example through `:Mason`. Julia and R need their language server package installed in the language itself too:

```bash
# Julia: LanguageServer.jl where nvim-lspconfig's julials reads it
julia --project=~/.julia/environments/nvim-lspconfig -e 'using Pkg; Pkg.add("LanguageServer")'
```

```r
# R
install.packages("languageserver")
```

[Language servers](language-servers.md) says what each server needs.

## When something is downloaded

jupynvim downloads a helper in these cases:

- when your plugin manager runs the build step, or you run `:JupynvimInstall`;
- when you open a notebook and the backend is missing or doesn't match the plugin;
- in the background, when the library or the web helper is missing and something needs it.

A notice in the message line says what is happening, for example `jupynvim: fetching jupynvim-core v<version> ...`. When a notice had to be shortened to fit, `:messages` and the log have the whole line.

To download nothing unless you ask, set `auto_install = false`. Then `:JupynvimInstall` is the only thing that installs, and connecting to a [remote computer](remote.md) sends nothing there either.

The library is also left alone when you turned it off with `native = false`, when you named one of your own with `native.path` or `JUPYNVIM_NATIVE`, and when the plugin's folder can't be written to.

No browser is ever downloaded unless you run `:JupynvimWeb install`. [Web pages in outputs](web-engine.md) explains when you would.

## Computers that can't reach GitHub

`JUPYNVIM_RELEASE_BASE` points every download at a copy of the release files that you host. It is laid out like GitHub's own release downloads, `<base>/<tag>/<asset>`, where the tag is the release's name and the asset is the file. The base is an `https://` address or a `file://` directory. Each file needs its signature beside it, as `<asset>.sig`, because downloads from a copy are checked the same way, and a file without its signature is refused. Any other kind of address, plain `http://` included, is refused and nothing is downloaded.

[What jupynvim downloads](downloads.md) explains that check, and how to run only what you built yourself.
