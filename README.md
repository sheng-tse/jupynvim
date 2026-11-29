# jupynvim

[![release](https://img.shields.io/github/v/release/sheng-tse/jupynvim?label=release&labelColor=24292f&color=F58426)](https://github.com/sheng-tse/jupynvim/releases)
[![downloads](https://img.shields.io/github/downloads/sheng-tse/jupynvim/total?labelColor=24292f&color=006BB6)](https://github.com/sheng-tse/jupynvim/releases)
[![license](https://img.shields.io/badge/license-MIT-006BB6?labelColor=24292f)](LICENSE)
[![Neovim](https://img.shields.io/badge/Neovim-0.11%2B-006BB6?logo=neovim&logoColor=57A143&labelColor=24292f)](https://neovim.io)

Open `.ipynb` files in Neovim and edit them like a real notebook. Cells with
borders, inline images, real Jupyter kernels, and an LSP that actually
understands the file. Built on a Rust backend that talks the Jupyter wire
protocol directly, with no Python remote-plugin layer.

It also works over SSH: point it at a remote machine or an HPC cluster and the
editor stays local while files, kernels, terminals, and search run on the
remote. The demo below is a remote session.

https://github.com/user-attachments/assets/2a3fbd17-561d-4c37-b856-a912944f88f8

## Highlights

- Open and save `.ipynb` files natively. `:w` writes nbformat v4 JSON, and
  unknown fields round-trip untouched.
- Cells render as visual blocks with virtual-line borders and execution-count
  badges. You edit inside cells with vim motions, and treesitter highlights
  only the code lines.
- Real Jupyter kernels via the wire protocol over ZMQ with HMAC-SHA256.
  Pick any installed kernelspec. Outputs render inside the cell, including
  text, errors, plots and other images, and animated GIFs. Notebooks pinned
  to a specific kernel version still open when only a related version is
  installed, via prefix and language fallback.
- Outputs show their terminal colors: the 16 colors from your terminal's own
  palette, 256 colors, truecolor, bold, dim, italic, underline styles,
  strikethrough, and reverse, in results, displayed text, streams, errors, and
  tracebacks. Other escape sequences are removed. The cell footer names the
  kernel's language (Julia, R, Python, and so on).
- Inline images using the Kitty graphics protocol, decoded, resized and
  encoded in Rust inside Neovim, with no converter program. PNG, JPEG, GIF,
  WebP, BMP and SVG show at their natural size at the display's scale, scaled
  down to fit the window, and drawn at the terminal's own pixels, so a plot is
  as sharp as the screen. A terminal on the same machine reads an image from
  shared memory (or a temporary file), so what goes through the terminal is
  one short escape however big the plot is. Animated GIFs, APNGs and animated
  WebPs play at their own speed: every frame goes to the terminal once, and
  the animation is a colour change per frame, so nothing is sent while it
  plays and nothing at all while it is out of view. A notebook with a hundred
  plots opens about as fast as one without: its cells are laid out at once
  from each image's size, and an image's bytes are fetched when its cell nears
  a window. Any terminal other than kitty and Ghostty gets the same images as
  half blocks in colour (see Images).
- Markdown cells render with their own highlight overlay. Embedded
  `data:image/...;base64,...` URIs get rewritten to short placeholders so the
  buffer stays small while images still display.
- LSP that works on `.ipynb` for pyright, basedpyright, pylsp, ruff, ty,
  Julia's LanguageServer.jl and R's languageserver. A name imported or
  defined in an earlier cell is known in every later cell, and diagnostics,
  hover, completion, go to definition, references and rename work across
  cells and land on the right rows. Markdown text and outputs never reach a
  server, so they cause no fake errors, and magics and shell lines are
  blanked for the servers that cannot parse them.
- The kernel's environment reaches every server, the way VS Code does: the
  interpreter and its packages for the Python servers, the kernel's project,
  its workspace folders and `JULIA_LOAD_PATH` for Julia, and the kernel's
  library paths for R. A server starts in the notebook's own project, not in
  the folder Neovim was started in, and follows the kernel when it changes.
- LSP notebook protocol for notebook-aware servers (Astral's `ty`, ruff, and
  any server that advertises `notebookDocumentSync`). jupynvim sends
  `notebookDocument/didOpen` and `didChange` with one document per code cell,
  and every position in a request and an answer moves between the cell and
  the buffer row. What a server says about a notebook from another file (a
  rename started in a `.py` module, references found there) lands on the
  notebook's rows too.
- Rename and code actions from a language server work in cell command mode as
  they do in edit mode, and a server enabled after a notebook opened still
  attaches to it, with no polling, once per notebook. An edit changes the code
  rows only: Markdown cells, separators and outputs keep their text, and an
  edit that would change them is not applied (one warning).
- `:w` runs the save events a file write runs, so format on save works as in
  any buffer: a `BufWritePre` that calls `vim.lsp.buf.format()`, LazyVim's
  autoformat, conform.nvim, and formatter.nvim, neoformat and ALE set up as
  their READMEs say. A save hook or a formatter changes the code cells only,
  and each formatted result lands in its own cell or is not applied (one
  warning), so Markdown cells and outputs are never reformatted. A remote
  notebook's save makes no folder on this machine.
- While a cell runs, hover and completion come at the language server's own
  speed (the kernel's answer joins once it is idle), and a server without
  notebook support is told the code only when the code changes, so a cell that
  streams output costs it nothing.
- Kernel-driven completion and hover for any language. A virtual LSP proxies
  the running kernel's `complete_request` and `inspect_request`, so names
  defined in earlier cells show up in completion and `K` brings up the
  kernel's own docstring. nvim-cmp and blink.cmp consume it through the
  standard LSP client. Works for Python, Julia, R, or anything else whose
  kernel implements those messages.
- Auto-detect a project-local `.venv`, or a Pixi project's default env. If
  a notebook lives next to (or inside) a uv/poetry/pdm project with a
  `.venv` containing `ipykernel`, the kernel spawns from that interpreter
  directly. A Pixi project works the same way: its default env
  (`.pixi/envs/default`) is used when there is no venv (`.venv`, `venv` or
  `env`) beside it and ipykernel is installed in it. No need to
  `python -m ipykernel install --user --name foo` per project.
- Multi-image markdown cells are supported. `<leader>nD` deletes one image
  and `u` brings it back.
- Remote over SSH. Connect to a machine or HPC cluster and edit notebooks
  whose files and kernels live there, with a remote file browser, PTY
  terminals, and ripgrep search, all over one `ssh` connection. Works even
  where SFTP and inbound ports are blocked (tested on PSC Bridges-2). On
  connect, the remote gets the signed Linux backend of the plugin's release,
  checked on both ends.
- Per-cell execution timing. Each run shows an elapsed-time badge in the
  cell's footer border, persisted in the notebook so it survives save and
  reopen. Clearing the output clears it. Run all, run above and run below
  mark every cell they submit `[*]` the JupyterLab way, with a grayed dot
  while a cell waits behind the running one. A restart, a kernel that dies
  and a backend that exits release the waiting cells.
- Jupyter widgets from ipywidgets 8 talk to the kernel. `tqdm.notebook` and
  `tqdm.auto` bars update live until they reach 100%. An Output widget captures
  the prints and displays made inside it, plots included. The widget state is
  saved in the notebook, so a saved notebook shows its widgets without a kernel.
  Widgets draw as text for now.
- Signed releases: every prebuilt binary is signed, and the installer and
  the remote deploy check each signature with `ssh-keygen` before the binary
  is used.
- Streaming output stays smooth: the backend batches stream text into 16 ms
  windows, a notebook is drawn at most about 30 times a second, and reading
  the backend's messages costs time linear in their size, as does building a
  stream output with `libjupynvim`, so a multi-megabyte image or a training
  log of tens of megabytes does not stall the editor.
- One Rust binary, one Lua plugin. No `pynvim`, no `jupyter_client`, no
  `image.nvim`, no Node-based notebook server.

## Requirements

- Neovim 0.11 or newer. 0.12 is recommended: it writes images in order with
  the screen (see Limitations).
- A terminal that implements the Kitty graphics protocol with Unicode
  placeholders: kitty or Ghostty 1.3+. WezTerm is not yet supported for inline
  images (its Kitty-graphics support lacks the Unicode placeholders jupynvim
  uses), and neither is mosh or a plain xterm. Pictures are drawn only for a
  terminal that names itself Ghostty or kitty and confirms how it reads them
  (see [How an image reaches the terminal](#how-an-image-reaches-the-terminal)).
  Any other terminal, such as a plain xterm or GNU screen, and a terminal
  that gives no answer within 1.5 seconds, such as mosh, gets every image as
  half blocks in the terminal's colours instead, with nothing to install
  (`image_renderer = "text"` asks for that anywhere); the rest of the editor
  works the same.
- Rust toolchain (`cargo`) only where no prebuilt binary runs. Prebuilt
  `jupynvim-core` binaries are made for macOS arm64, Linux x86_64 and Linux
  arm64; the install hook, or the first notebook you open, downloads the one
  for your machine, checks its signature, and checks that it runs before it
  is used. Other platforms fall back to building locally.
- OpenSSH 8.1 or newer, for `ssh-keygen`, which checks the signature of every
  prebuilt binary (see [Security of the prebuilt
  binary](#security-of-the-prebuilt-binary)). macOS and current Linux
  distributions have it. Where `ssh-keygen` is missing or older (RHEL 8 and
  its rebuilds, Amazon Linux 2), no prebuilt is used and cargo builds the
  backend instead, from the build hook or `:JupynvimInstall`; a remote then
  gets a backend only from a build of your own (`dev_core` or `local_core`,
  see [Remote workspace](#remote-workspace-ssh)).
- `curl`, which downloads the prebuilt binaries and the release a remote
  gets. macOS and most Linux distributions have it; without it the same
  holds as without `ssh-keygen`.
- The in-process library `libjupynvim` comes with the same install. A
  prebuilt is made for macOS arm64 and x86_64 and for Linux x86_64 and arm64,
  and the installer fetches it on all four, also on macOS x86_64, where
  `jupynvim-core` itself has no prebuilt and is built with cargo. Its
  signature is checked the same way. `cargo build --release` in `core/`
  builds it next to `jupynvim-core`. Neovim loads it through LuaJIT's FFI and
  runs heavy work on its worker threads, never on the UI thread. It decodes,
  resizes and draws every image. Without it, or on a Neovim built without
  LuaJIT, everything else works as before, and of the images only PNG shows
  (see Images).
- A Jupyter kernel installed for the language you intend to use. See below.
- For tmux users: enable Kitty-graphics passthrough in your tmux config:

  ```tmux
  set -g allow-passthrough on
  ```

  Without this, image cells render as blank space because tmux drops the
  Kitty graphics escapes. jupynvim reads the option and does not wait for
  that to show: with `allow-passthrough` off its images are text (half
  blocks) at once, and it says so once per Neovim session. The message
  line shows the form that fits the screen, `jupynvim: images show as
  text until tmux allow-passthrough is on: run tmux set -g
  allow-passthrough on` on a wide one and `jupynvim: images show as text
  until tmux allow-passthrough is on` on an 80-column one, with no
  prompt to dismiss. With Neovim's own `vim.notify`, `:messages` holds the
  whole line, `jupynvim: tmux passes no images to the terminal
  (allow-passthrough is off), so they show as text. Add "set -g
  allow-passthrough on" to your tmux.conf, or run: tmux set -g
  allow-passthrough on`. A notification plugin that replaces `vim.notify`
  (noice.nvim, snacks.notifier, nvim-notify) gets only the form that fits,
  and the whole line is in `lua.log`. Running that command is
  enough: while the option is off jupynvim asks tmux again every 3
  seconds, and the images appear as pixels within 5 seconds of it being
  on. Set
  `JUPYNVIM_DISABLE_TMUX_PASSTHROUGH=1` if you have `TMUX` set but are not
  actually inside a multiplexer.

  tmux passes an image to the terminal only while it shows the pane, and a
  terminal that attaches later was never sent what the others got. jupynvim
  asks tmux about the pane (one `tmux` process, at most five a second) and:

  - writes nothing for a pane tmux does not show, and sends what is on
    screen when it is shown again: its window is not the current one, a
    sibling pane is zoomed over it, or it is in copy mode (a popup over it
    changes nothing). With `allow-passthrough all` tmux passes the images
    of a window that is not shown, so only copy mode holds them;
  - sends what is on screen again when a client it has not seen before
    shows the pane: `tmux attach` from
    another terminal (or the same one), a second terminal, or
    `switch-client` back into the session. The terminal is asked again
    what it is and how it reads images, and its name (the client's terminal
    name, `ghostty` or `kitty`) is how jupynvim knows it draws images
    inside tmux. While two or more clients show the pane, images go
    through the terminal's stream (direct transmission) instead of shared
    memory or a file, since the first terminal to read such an object
    removes it for the other.

  Which medium the terminal reads is asked of it, and tmux hands the
  terminal's answers to the pane that has the focus, not to the pane that
  asked. While another pane of the editor's window has the focus (a split
  beside it, for one), the terminal is asked nothing, because tmux would
  hand its answers to that pane. Images go by direct transmission when tmux
  names the terminal Ghostty or kitty, and as text otherwise. The question
  follows when the editor's pane gets the focus. Where images went by
  direct transmission, only the medium of later images changes: nothing is
  drawn or sent again. Where they were text and the terminal confirms a
  way, they turn to pixels and every notebook is drawn again. tmux can
  also lose the question on its way: it drops what a pane wrote for a
  terminal that reads slowly and redraws that terminal from the screen. So
  when nothing at all comes back within 1.5 seconds and tmux names every
  terminal Ghostty or kitty, images go by direct transmission and the
  question is asked again a few times (and whenever the editor's pane gets
  the focus back); a terminal tmux does not name as one of those gets text.

  To hear of these changes without polling, jupynvim adds one entry to each
  of the global tmux hooks `client-attached`, `client-detached`,
  `client-session-changed`, `session-window-changed`,
  `window-layout-changed`, `pane-mode-changed` and `window-pane-changed`,
  the first time an image is asked for. The entry (`run-shell -b "kill -WINCH <pid> ..."`, with the
  Neovim process id in a trailing `: jupynvim-<pid>`) sends this Neovim a
  window-change signal, and it is appended after your own entries and
  leaves them alone. All of them are removed when Neovim exits (`tmux
  show-hooks -g` and `tmux show-hooks -gw` list them while it runs); an entry left by a Neovim that
  was killed is removed by the next one. A session with hook tables of its
  own for one of these gets the entry there too. tmux redraws every
  terminal after a hook is set, and while that redraw waits for a terminal
  that reads slowly, tmux passes none of the pane's images to it: the text
  is redrawn afterwards, and the pictures written meanwhile are lost. So
  the hooks go in before anything is drawn, and the first image is sent
  once a small request written after them is seen to reach the terminal
  (answered, or a shared-memory object it read). When none is seen in
  time, the first image goes anyway: after 8 seconds when an answer can
  come and tmux names every terminal Ghostty or kitty, which answer once
  they read the request, and after 0.3 seconds otherwise, as on Neovim 0.11
  or while another pane has the focus, where no answer reaches the editor.
  The request is repeated for up to 15 seconds, and when one is seen after
  an earlier one was not, the images sent since are sent again.
  `:checkhealth jupynvim`
  shows the option, the hooks, whether tmux shows the pane and whether the
  editor's pane has the focus.

  jupynvim auto-switches `image_renderer = "kitty"` to `"placeholder"`
  inside tmux because direct placement places at fixed screen coords and
  doesn't auto-clean. Set `JUPYNVIM_FORCE_KITTY_IN_TMUX=1` to override.

Nothing else is needed for images: no image converter and no character-art
program. A terminal other than kitty and Ghostty gets the built-in half-block
renderer (see Images).

### Kernels

Install the kernel for whichever language you plan to run. jupynvim picks up
anything that shows in `jupyter kernelspec list`.

```bash
# Python (one per env you want to use)
pip install ipykernel

# Julia
julia -e 'using Pkg; Pkg.add("IJulia")'

# R
R -e 'install.packages("IRkernel"); IRkernel::installspec()'
```

Widgets need ipywidgets 8 in the kernel's environment, next to `ipykernel`:

```bash
pip install "ipywidgets>=8,<9"
```

Kernel-driven completion and hover work as soon as the kernel is running.
The editor-side LSPs covered above (basedpyright for Python, `julials` for
Julia, `r_language_server` for R) are optional and live in your normal
nvim-lspconfig / mason setup. Install them through `:Mason` like any other
language server. Julia and R additionally need the underlying language
package installed in their own runtimes, since mason only ships the
wrappers. What each server needs and what jupynvim passes it is in
[docs/language-servers.md](docs/language-servers.md).

```bash
# Julia: LanguageServer.jl where nvim-lspconfig's julials reads it
julia --project=~/.julia/environments/nvim-lspconfig -e 'using Pkg; Pkg.add("LanguageServer")'
```

```r
# R
install.packages("languageserver")
```

## Install

With [`lazy.nvim`](https://github.com/folke/lazy.nvim):

```lua
{
  "sheng-tse/jupynvim",
  build = function(plugin)
    local install = loadfile(plugin.dir .. "/lua/jupynvim/install.lua")()
    install.run(plugin)
  end,
  config = function()
    require("jupynvim").setup({
      log_level = "info",
      image_renderer = "placeholder",  -- "placeholder", "kitty", or "text"
    })
  end,
}
```

That's it. Open any `.ipynb` and the kernel auto-starts based on the
notebook's `kernelspec` metadata.

With Neovim 0.12's built-in `vim.pack`, following release tags so the
plugin and its backend binary always move together:

```lua
vim.pack.add({
  { src = "https://github.com/sheng-tse/jupynvim", version = vim.version.range("*") },
})
require("jupynvim").setup({})
```

vim.pack has no build step, so the first notebook you open downloads the
backend binary that matches the plugin, and does it again after an update
changes the version. To install at install time instead, register this hook
before `vim.pack.add`:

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

With [`mini.deps`](https://github.com/nvim-mini/mini.nvim), the same call
goes in its hooks. Pin `checkout` to a release tag, since the binary is
matched to the release the plugin came from:

```lua
local function build(p) dofile(p.path .. "/lua/jupynvim/install.lua").run({ dir = p.path }) end
MiniDeps.add({ source = "sheng-tse/jupynvim", checkout = "v0.4.6",
               hooks = { post_install = build, post_checkout = build } })
```

Any other way works too, a manual clone included. Run `:JupynvimInstall`
once, or just open a notebook. `:checkhealth jupynvim` shows what is
installed and what is missing. What that first open says of the backend
(that it fetches the release, that the install failed, that an old one
runs), and each note of the install it runs (the download, the verified
signature, the installed binary, a refused download), is one line that fits
the message line, for example `jupynvim: fetching jupynvim-core v<version> ...`
or `jupynvim: jupynvim-core download refused: bad signature`; the whole line,
with the path it looked at or what the signature check said, is in
`:messages` and the log, and a first open never stops at a hit-enter prompt.
`:JupynvimInstall` and the install hooks say each note as it is. Set
`auto_install = false` if you would rather nothing is downloaded without you
asking; a connect to a remote then downloads and uploads no prebuilt either.

The installer fetches the in-process library `libjupynvim` together with
`jupynvim-core` on all four platforms, also on macOS x86_64, where
`jupynvim-core` itself is built with cargo (a cargo build makes the library
too, and then nothing is downloaded over it). If the library is
missing or out of date when you open a notebook, whichever `jupynvim-core`
you use (the plugin's own, `core_path` or one on `PATH`), or when a feature
first needs it, it is fetched in the background while you keep working,
unless `auto_install` is off, the library is turned off, `native.path` or
`JUPYNVIM_NATIVE` names a library of your own, or the plugin's directory is
not writable. `:checkhealth jupynvim` shows whether it loaded and from where.

The web engine's helper, `jupynvim-web`, comes the same way: the installer
fetches the prebuilt for macOS arm64 and x86_64 and for Linux x86_64 and
arm64 (a cargo build in `core/` makes it too), and when it is missing, the
web engine's first use fetches it in the background. Only the web engine
needs it; without it everything else works. It holds no browser
engine: it drives the system's WebKit or an installed Chrome (see
[Rich outputs and the web engine](#rich-outputs-and-the-web-engine)).

`JUPYNVIM_RELEASE_BASE` points every download, the installer's and the
remote deploy's, at a mirror laid out like the GitHub release downloads
(`<base>/<tag>/<asset>`, an `https://` mirror or a `file://` directory), for
machines that cannot reach GitHub. The mirror must carry each asset's
signature beside it, as `<asset>.sig`: downloads from a mirror are checked
the same way, and an asset without its signature is refused. Any other
scheme, plain `http://` included, is refused and nothing is downloaded.

## Security of the prebuilt binary

The installer, whether it runs from a build hook, `:JupynvimInstall` or the
first time a notebook opens, downloads `jupynvim-core` and the library
`libjupynvim` from the GitHub release over HTTPS, then runs or loads them.
Every asset of a release is signed in the release workflow with an Ed25519
key kept in a protected GitHub environment, and its signature is published
beside it as `<asset>.sig`. Before an asset is run or loaded, the installer
checks its signature with `ssh-keygen -Y verify` against the keys in
`keys/allowed_signers`, which comes with the plugin. A signature covers the
asset's exact bytes and the release tag, so a file that was changed, a file
from another release and a file another key signed all fail the check. A
good install shows `jupynvim: signature verified`.

A missing or bad signature is refused, and so is every download on a machine
that cannot check one: one with no `ssh-keygen`, or one older than OpenSSH
8.1. A refused `jupynvim-core` is then built from source with cargo by the
build hook or `:JupynvimInstall`, unless a Ctrl-C stopped the download of
its signature; otherwise you get a message that names the release and what
failed. A refused library is not installed, and jupynvim runs without it.
What the messages say:

- `jupynvim: release downloads cannot be checked here (<why>). Refusing <asset> from <tag>.`,
  once per `:JupynvimInstall`, where `<why>` is, for example,
  `ssh-keygen not found; it comes with OpenSSH 8.1 or newer`,
  `this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: <its first line>`,
  `ssh-keygen gave no answer within <N> ms` (a machine too busy to answer in
  time; the next run asks again),
  `the signature self-test could not write its files in <dir>` (a temp
  directory that is full or not writable, a full tmpfs `/tmp` included: free
  space there, or set `TMPDIR` to a writable directory), or a reason about
  the plugin's `keys/allowed_signers`: it lists no release key, it is not
  there or cannot be read, or one of its lines is not a key line it can use
  (a hand-edited file). `:checkhealth jupynvim` gives the same reason with
  what to do.
- `jupynvim: <tag> publishes no signature for <asset>. Refusing it.`,
  `jupynvim: <asset> from <tag> failed its signature check (<why>). Refusing it.`
  and
  `jupynvim: the signature of <asset> from <tag> could not be downloaded (<why>). Refusing it.`
- A download this machine cannot store (a full disk, an exceeded quota, a
  read-only plugin directory or cache) gives curl's own line:
  `could not store <asset> in <dir>: <curl's line>`, and for a signature
  `jupynvim: could not store <asset>.sig from <tag> in <dir>: <curl's line>. Refusing <asset>.`
- For `jupynvim-core`, opening a notebook then says
  `jupynvim: could not install the prebuilt jupynvim-core of <tag> (<why>). Run :JupynvimInstall to build it with cargo, or set core_path.`,
  and the build hook or `:JupynvimInstall` builds it with cargo or, when
  cargo is not installed, says
  `jupynvim: no prebuilt jupynvim-core of <tag> could be installed (<why>) and cargo is not on PATH. Install a Rust toolchain and run :JupynvimInstall, or set core_path.`
- A Ctrl-C during the download of `jupynvim-core` or of its signature
  stops the install there: nothing is built with cargo, and neither the
  library nor `jupynvim-web` is fetched after it. A Ctrl-C during the
  signature's download first says
  `jupynvim: the download of <asset>.sig from <tag> was interrupted. Refusing <asset>.`
  Opening a notebook then says
  `jupynvim: the prebuilt jupynvim-core of <tag> was not installed (<why>). Run :JupynvimInstall to install it, or set core_path.`,
  and the build hook or `:JupynvimInstall` says
  `jupynvim: the prebuilt jupynvim-core of <tag> was not installed (<why>); the install stopped there.`,
  where `<why>` is `the download of <asset> was interrupted` or
  `the download of <asset>.sig was interrupted`.
- `:checkhealth jupynvim` puts the verdict first,
  `prebuilt downloads are refused: <why>`, and one line of advice for that
  reason.

Each release also publishes `SHA256SUMS`, the SHA-256 of every asset, and
its signature, `SHA256SUMS.sig`, for people who compare checksums by hand.
The installer does not use them: each asset's own signature already covers
its bytes. A release also carries a GitHub build provenance attestation, so
the GitHub CLI can confirm that a file was built by this repository's
release workflow:

```sh
gh attestation verify <file> --repo sheng-tse/jupynvim
```

To check a downloaded asset yourself, put its `.sig` beside it and run this
in the plugin's directory, with `<version>` the release's version without
the `v` (`0.5.0` for `v0.5.0`) and `<asset>` the downloaded file:

```sh
ssh-keygen -Y verify -f keys/allowed_signers -I jupynvim-release -n jupynvim-release-v<version> -s <asset>.sig < <asset>
```

A good signature prints
`Good "jupynvim-release-v<version>" signature for jupynvim-release with ED25519 key SHA256:...`
and exits 0; any other answer means the file is not the one the release
signed.

The release key is rotated in `keys/allowed_signers`: the key that signs new
releases goes on a plain line with no option (OpenSSH 8.1 to 8.6 skip a line
that has one), and a retired key keeps its line with a `valid-before` date,
after which nothing it signed verifies.

If you would rather not run the prebuilt `jupynvim-core`, point `core_path`
at a binary you built yourself, or build from source (the installer falls
back to `cargo build` on unsupported platforms). `core_path` covers only
`jupynvim-core`: the library prebuilt still comes with every core, from build
hooks, `:JupynvimInstall`, the first notebook open and a feature's first use.
To run no prebuilt code at all, set `auto_install = false` and either build
both with `cargo build --release` in `core/` (and skip the build hook and
`:JupynvimInstall`, which fetch the prebuilts), or point `core_path` at your
own build and turn the library off with `native = false`. A remote then runs
only what you put there, or what `dev_core` or `local_core` uploads.

The library prebuilt, `libjupynvim`, loads into Neovim's own process, so
once its signature verifies it must also load in a separate Neovim and
report the plugin's version and a compatible interface before it is moved
into place. A library that fails any of these checks is never installed,
jupynvim runs without it, and a refusal by the background install is shown
in a one-line notice.

On a machine that cannot check signatures at all (an `ssh-keygen` older than
OpenSSH 8.1, or none), the library is not downloaded, and the first notebook
says so once:
`jupynvim: libjupynvim not checked here; build it, or native = false`.
There are two ways on: build the library yourself with
`cargo build --release` in `core/`, or turn it off with `native = false` in
`setup()`; the editor works without it, with PNG images only. The verdict
is kept with the `ssh-keygen` and the `keys/allowed_signers` it was found
with, so later sessions say nothing, and the first notebook after either of
them changes (an OpenSSH upgrade, for example) checks again.
`:JupynvimInstall` asks again whatever is kept.

The web engine's helper prebuilt, `jupynvim-web`, is checked the same way:
its signature must verify against `keys/allowed_signers` and it must report
the plugin's version before it is moved into place; one that fails is never
installed, and only the web engine goes without it. A refusal by the
background install is shown in a one-line notice, and on a machine that
cannot check signatures the web engine's first use says so once:
`jupynvim: jupynvim-web not checked here; build it or disable web`
(build it with `cargo build --release -p jupynvim-web` in `core/`, or set
`web = { enabled = false }` in `setup()`).

## Quick start

Open an existing notebook with `:edit my-notebook.ipynb` or create a fresh
one with `:JupynvimOpen new-notebook.ipynb`.

Inside the buffer, move your cursor into a code cell and press `<leader>nr`
or `<S-CR>`. The execution count badge cycles to `[*]`, then `[1]`, and the
output appears below the cell's bottom border. `<leader>nb` adds a
code cell below, `<leader>nm` converts it to markdown, and `<leader>nK`
opens a picker listing every installed kernelspec.

`:w` saves. `:wqa` works as expected even if you only ran cells. jupynvim
flips the `modified` flag on every output event so vim's "unchanged" check
doesn't skip the save.

## Remote workspace (SSH)

Point jupynvim at a remote machine and the editor runs locally while the
notebook, its kernel, the file tree, terminals, and search all run on the
remote. Only `jupynvim-core` runs there; cursor motion and rendering never
cross the link. It is built on plain `ssh` (one connection, multiplexed), so
it works on clusters where SFTP/scp are disabled and inbound ports are
firewalled. It is tested against PSC Bridges-2.

Declare a profile in `setup`:

```lua
require("jupynvim").setup({
  remote = {
    cluster = {
      host = "user@cluster.example.edu",   -- or an ~/.ssh/config Host alias
      core_path = "~/.local/bin/jupynvim-core",
      -- ssh_args = { "-J", "jumpbox" },    -- optional ProxyJump etc.
      -- dev_core = true,  -- upload your own build, not the signed release
      -- local_core = "~/builds/jupynvim-core",  -- or upload the binary at this path
    },
  },
})
```

Then connect and open a notebook:

```vim
:JupynvimConnect cluster
:JupynvimOpenRemote cluster:~/work/train.ipynb
```

`:JupynvimConnect` opens a short-lived terminal split for the SSH handshake
(password, 2FA) and sets up a ControlMaster socket, so it survives `nvim`
restarts and later opens reuse it without re-authenticating. With no argument
it shows a picker; a bare `user@host` (or any `~/.ssh/config` Host) connects
ad hoc. While the split is in terminal mode the message line shows
`-- TERMINAL --` (with 'showmode', Neovim's default), so the split says what
to do on its own top line,
`jupynvim: authenticate <alias> here; press i if you clicked away` (on a
narrow window `authenticate <alias> here; press i to type`), and the
explorer, the backend update and their notices come once you have logged
in. A failed login turns that line into
`jupynvim: <alias> connect failed (code=N); :q closes this split`.

On connect, a Linux remote gets the backend that matches the plugin, uploaded
to `core_path` when it is missing there or differs. By default that is the
signed Linux release binary of the plugin's version for the remote's CPU
(x86_64 or arm64). A remote other than Linux gets nothing uploaded:
`jupynvim: <alias>: <os>: nothing uploaded; local_core uploads yours`. A
backend you put at `core_path` there goes on running; with none there, the
line then says
`jupynvim: <alias>: <os>: no backend started; local_core uploads yours`.
The release is downloaded on this machine once per release, into
`stdpath("cache")/jupynvim/release/<tag>/`, and its signature is checked here
the way the installer checks one, when it is downloaded and again right
before each upload. While that download runs (about 5 MB), the message line
says
`jupynvim: downloading the signed v<version> backend for <alias> ...`.
It goes up over the connection that is already open, and the remote checks
it once more before it replaces `core_path`: its SHA-256 must be the one
checked here, and where the remote's own `ssh-keygen` can check signatures
(OpenSSH 8.1 or newer) the signature is verified there too. The notice says
which,
`jupynvim: backend v<version> updated on <alias> (signature checked)` or
`jupynvim: backend v<version> updated on <alias> (checksum checked there)`.
A remote that already has it gets nothing. Another release's folder in the
cache is removed once it has gone unused for a day, so Neovims of different
plugin versions that share the cache keep theirs.

Your own build goes up only when the profile asks for it: `dev_core = true`
uploads the cross build of this checkout (`:JupynvimCrossBuild`, redone on
connect when the sources are newer; it needs zig and cargo-zigbuild 0.23 or
newer), and `local_core = "<path>"` uploads the binary at that path, which
must be one the remote can run; on a remote other than Linux, or a CPU with
no release, it is the only way to have a backend uploaded. A
plugin version with no release yet, such as a development checkout, says
`jupynvim: <alias>: no signed v<version> backend for <arch>; dev_core uploads yours`.
`:checkhealth jupynvim` lists what each profile uploads.

With `auto_install = false` a connect neither downloads nor uploads the
release, not even one cached here, and says nothing of it (the log has a
line). A backend already at `core_path` goes on running; with none there,
the backend's start says
`jupynvim: <alias>: auto_install is off; no backend started`, which on a
narrow message line keeps the reason first, for example
`jupynvim: <alias>: auto_install is off` or, narrower still,
`jupynvim: auto_install off`. With a `setup_cmd` or `slurm`, which can be
what exits, the backend's exit is said with the reason while no backend
has answered from that `core_path` since Neovim started or the last
`:JupynvimDisconnect`:
`jupynvim-core (<alias>) exited (code=N); auto_install is off`. Once one
has, such an exit of a backend that was running (a job that has ended) is
said alone, as `jupynvim-core (<alias>) exited (code=N)`, and a start that
exits before it answers is said alone as a backend that did not start,
`jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is gone`,
or `jupynvim: <alias> did not start; :JupynvimConnect <alias>` where that does
not fit the message line. For an alias whose backend runs in a Slurm job,
through `slurm` or `:JupynvimUseJob` (a login node with no `srun`, say),
that line names a new job first:
`jupynvim: the <alias> backend could not be started (code=N). :JupynvimUseJob <alias> <new jobid> if its job ended, :JupynvimConnect <alias> if the connection is gone`,
or a shorter form down to
`jupynvim: <alias> did not start; :JupynvimUseJob <alias> <new jobid>`.
`dev_core` and `local_core` are a build you asked for, so they still go up.
With no ssh master (a key login before any `:JupynvimConnect <alias>`, or
after the master has gone) no deploy runs: a remote with no backend says
only that its backend could not be started
(`jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is gone`),
with `auto_install` on or off, and nothing is downloaded, uploaded or tried again until
`:JupynvimConnect <alias>`.

When the release cannot go up, the remote keeps what it had and the connect
goes on with that. A remote with no backend yet then has none to start,
until the release can go up or the profile sets `dev_core` or `local_core`.
For a profile with no `setup_cmd` or `slurm`, the notice takes the place
of the backend's exit and adds `no backend started`, its cause first: where
that does not fit the message line, the notice alone shows there (at 80
columns `jupynvim: <alias>: v<version> backend refused: bad signature`, at
50 `jupynvim: <alias>: backend refused`, or `jupynvim: backend refused`
where the alias does not fit) and `:messages` has the whole line;
with one, the exit is said and `:messages` keeps the notice; `auto_install = false` says no
notice before it, so there the exit's line names it.
A command that needed that backend, an open or a search, leaves the notice
there and puts its own failure in the log.
From a machine that cannot
check signatures (no `ssh-keygen` of OpenSSH 8.1 or newer), or that has no
`curl` while the release is not cached here yet, a remote gets a backend
only from `dev_core` or `local_core`. The notice says why, for example
`jupynvim: <alias>: v<version> backend refused: bad signature`,
`jupynvim: <alias> refused the backend: <why>` when the remote's own check
refuses it,
`jupynvim: <alias>: backend not checked: ssh-keygen too old` when this
machine cannot check signatures,
`jupynvim: <alias>: curl not found; install it or set dev_core` when it has
no `curl`,
`jupynvim: <alias>: backend not checked: could not write temp files` when
this machine's temp directory is full or not writable (a full tmpfs `/tmp`
included), or
`jupynvim: <alias>: could not store the backend download; see the log` when
its disk is full. These last two are not remembered: the next connect after
space is freed tries again. A release download that fails,
`jupynvim: <alias>: backend download failed; set dev_core or local_core`, is
not tried again for 60 s by a connect you did not ask for, the one that
opening a remote file, a search or the explorer's first use makes while no
backend is running for the alias, since a host that drops packets would
hold the editor for about 46 s each time: such a connect says
`jupynvim: <alias>: backend download failed; :JupynvimConnect retries` at
once. Such a connect 60 s after the failure, over a live ssh master, tries
the download again. While
a backend is running for the alias, those actions use it and try nothing.
`:JupynvimConnect` restarts the backend for the alias and tries the
download at once, with no restart of Neovim; the kernels that backend runs
end, also when the command has to log in again while that backend still
runs on a connection of its own. A Ctrl-C during the
deploy is not remembered:
`jupynvim: <alias>: remote check interrupted; the next connect retries`,
`jupynvim: <alias>: download interrupted; the next connect retries`,
`jupynvim: <alias>: signature check interrupted; the next connect retries` or
`jupynvim: <alias>: upload interrupted; the next connect retries`. While a
failed download is held back for its 60 s, such a line ends
`; :JupynvimConnect retries` instead: a connect you did not ask for would
skip the download until then. A remote
that does not answer the deploy's first question, what it runs on, gets
nothing and goes on with what it has:
`jupynvim: <alias>: no OS or arch from the remote; backend not uploaded`. So
does one where the upload cannot be written beside a backend that can run,
such as a shared install this user cannot write to:
`jupynvim: <alias>: could not write to core_path; it keeps its backend`.
That is said once in a Neovim for each alias, host and `core_path`, and a
later connect puts the line in the log: for a directory that cannot be
written it spends only the check, and for one that is full (a home over its
quota, a full disk) it tries the upload again. Each connect
looks again: once the directory can be written, the next
`:JupynvimConnect` tries the upload again at once, with the explorer open
or not. A deploy that fails in
a way none of these covers says
`jupynvim: <alias>: the backend deploy failed; see the log`, and the
connect goes on.

A warning or an error of a connect or a deploy stays on screen until you
type a key, as does the line of a library download refused in the
background (on its signature, or for a bad `JUPYNVIM_RELEASE_BASE`): each
is held at the right edge of the row just above the message line, at any
`cmdheight`, up to three of them with the newest at the bottom. A held line
hides no later line, and none hides it: a command's own message, a mode
message such as `-- INSERT --` and another plugin's echo keep the message
line below it.
A key typed within two seconds of the newest leaves it, so a key already on
its way does not end it unseen; `:messages` has each once. A notice longer
than the message line shows a short form there: the first of its forms that
fits, whole, never one cut short; where the alias does not fit (a 50 column
window, a long profile name) the form leaves it out, for example
`jupynvim: unsupported arch ppc64le`, `jupynvim: backend refused`,
`jupynvim: now on job 34567890`. Its whole line is in `:messages`, right
before the short one, and in the log; nothing waits for Enter.
At `cmdheight` 0, where the next repaint wipes the message line, a progress
or success line (`downloading ...`, `backend ... updated`) shows where a held
line does, below any held ones, until the next notice or a key.

`core_path` is the one remote path of the backend binary, never a command
line. A bare name is found on the remote's `PATH` when the backend starts,
so nothing can be uploaded for it:
`jupynvim: <alias>: core_path is a bare name; backend not uploaded`. The
deploy's probe hands it to the remote as one single-quoted word, whatever
the login shell, and the remote's `/bin/sh` expands it once: a leading `~`,
`~/` or `~user/`, environment variables such as `$HOME`, `$WORK` or
`${SCRATCH}` (a shell variable set without `export` is empty there), and
the POSIX parameter forms such as `${SCRATCH:-$HOME}`. A `~` that an
expansion leaves at the start is expanded as a login shell would:
`${SCRATCH:-~}/bin` with no `SCRATCH` is `$HOME/bin`, `${SCRATCH:-~/s}` is
`$HOME/s`, and a `~user` from an expansion is that user's home when the
remote has such a user; any other is a path that does not resolve
(below), and nothing of the value runs. The path it finds is
what the deploy writes and the backend's start runs, so a `slurm` step on a
compute node with another environment still runs the file the probe found.
With no probe (`auto_install = false`), the backend's start has the
remote's `/bin/sh` expand it the same way. An environment or a wrapper
goes in `setup_cmd` (shell setup run before the backend starts, such as
`setup_cmd = "module load gcc"`) or `slurm` (a command the backend runs
under, such as `srun ...`), not in `core_path`. It may hold letters, digits,
space, non-ASCII letters (accented, CJK) and
`+ / = @ . _ : , ~ - # % ^ * ? [ ] { }`; a `$` must name a variable:
`$NAME`, `${NAME}`, `${#NAME}`, or `${NAME:-word}` and the like, with any
of the operators `:-` `-` `:=` `=` `:?` `?` `:+` `+` `##` `#` `%%` `%` and
a word of these characters. A quote, backslash, backtick, tab, newline or any of
`! & ; | < > ( )` is refused by the deploy before it sends anything, with
`jupynvim: <alias>: core_path has a character the remote shell cannot take`
(the backend's start still runs it as written), a `~user` with no `/`
after it (a home directory, not the backend's file) with
`jupynvim: <alias>: core_path names a home directory, not a file`,
and any other `$` (`$1`, `$$`, `$_`, `${1}`, a `$` at the end, an unclosed
`${`) with `jupynvim: <alias>: core_path has a $ that names no variable`.
A variable's name ends where a name cannot go on, so what follows it is
plain text (`$WORK[1]`, `$WORK:h`, and `$WORKé` is `${WORK}é`). A
`core_path` that does not expand there (`${SCRATCH:?}` with no `SCRATCH`)
gets `jupynvim: <alias>: core_path does not resolve there; backend not uploaded`,
and one whose expansion has a quote, backslash, `!`, backtick or control
character, or is empty, gets
`jupynvim: <alias>: core_path resolves to a path the remote shell cannot take`;
nothing is uploaded for either. A `core_path` that is a directory on the
remote is refused there, and nothing is moved into it.

Opening a remote notebook never freezes the editor. Its buffer is on screen at
once with one line saying what is being opened, the notebook fills it when the
remote answers, and `<C-c>` in that buffer stops the open.

Once connected:

- **Files.** Remote paths use the `jupynvim://<alias>/<path>` URI scheme.
  `:JupynvimExplorer` opens a browser for the remote tree; while a session is
  active, `<leader>e` (the project root of the remote file you are in, found
  by walking up for a `.git`) and `<leader>E` (the remote working directory,
  which `:JupynvimRemoteCd` moves) mirror what those keys mean locally, and
  your file and grep pickers target the remote too. These keys are borrowed
  only for the length of the session: if you already had a mapping, jupynvim
  restores it exactly when the session ends, so your leader menu is untouched
  when you are not connected. Keys you had not mapped stay bound and fall
  back to the local equivalent.
- **Terminals, VSCode-style.** A bottom PTY shell (`:JupynvimTerm` or
  `<C-/>`) and a second one on the right (`<leader>tr`) tile together, so you
  can run a job in one and keep working in the other. Resize with
  Shift+hjkl in normal mode (or Ctrl+arrows, also in insert). Both run on the
  remote, with vi editing on the shell prompt.
- **Search.** `:JupynvimGrep <alias> <pattern> [<path>]` runs ripgrep on the
  remote and fills the quickfix list.
- **Slurm.** `:JupynvimUseJob <alias> [<jobid>]` routes the kernel through an
  `srun` overlay so it lands on an allocated compute node. The job id is what
  Slurm takes: digits, with an array task (`4096_7`) or a component (`4096+1`)
  after them. Anything else, such as the `<new jobid>` of a hint typed as
  written, is refused with a usage line and changes nothing.
- **Exits that say why.** When a remote backend ends, the message names what
  ended it. A signal is named (`SIGKILL`, `SIGTERM`, `SIGHUP`). When the whole
  ssh session is taken down at once (the host's out-of-memory killer, a kill
  of the session's process group, a dropped connection) ssh itself reports
  status 255, which says nothing about the cause, so the message first reads
  `session or connection lost` (`connection failed` when the backend never
  answered). The wrapper that starts the remote backend keeps a small record
  of its session in `~/.local/state/jupynvim/exits/` (under `$XDG_STATE_HOME`
  when that is set on the remote), which it removes when the session ends by
  itself. A record older than 7 days is swept when another session starts,
  unless its session still runs on that host. The next backend reads a record
  that is left over, and the message then names the signal (`SIGKILL`, or
  `out of memory (SIGKILL)` when the host's memory limit ended it). On a Slurm
  alias a step that ran out of memory (`srun` exits 253) is named
  `out of memory (SIGKILL)`. Any other exit status shows as `code=N`; a
  backend that did not start adds the last line it wrote to stderr, and every
  line a backend writes to stderr is in the Lua log. A `:w` of a remote file
  that fails because its backend ended or could not start says why as an
  error, which a `:silent w` mapping shows too, and the buffer stays modified.
- **Multiple remotes.** Local and several remotes coexist. Every notebook
  talks to its own backend: a local notebook always runs, saves and completes
  on the local one, even while a remote session is active, and a remote
  notebook on its remote. `:JupynvimUseLocal` points the explorer, terminal
  and picker keys back at this machine without stopping any backend. A remote
  file is one buffer whichever of these names you use: `~/work/train.ipynb`,
  a relative name and the absolute path the explorer shows are the same
  notebook, and opening it again focuses the one that is open. A path through
  a symlinked directory or with a `..` step is a different name, and opens a
  second buffer. A notebook is open from one backend at a time: opening the
  same path from another remote, or locally, is refused until the first is
  closed with `:bwipeout`, and `:edit` of that path goes to the notebook
  already open. `:bdelete` only hides the buffer, which keeps its backend:
  `:edit` of the path (or `:buffer`) brings the remote notebook back and says
  so. After `:bwipeout`, `:edit`, a file explorer and `:JupynvimOpen` open the
  path from this machine.

### Neovim on the server: ssh, tmux and mosh

The workspace above keeps the editor on your machine. You can also run Neovim
itself on a server, in a terminal that is ssh'd in, and open notebooks there
with the plugin installed on the server (a prebuilt library and backend for the
server's architecture, as for any machine). Nothing is set up for it. Pictures
work as follows, and every row is checked against a real sshd, tmux and mosh by
the release check `bash tests/container/remote/remote_matrix.sh`:

- **Over ssh.** The terminal on your desk cannot open the server's memory or
  files, so the first two questions of [How an image reaches the
  terminal](#how-an-image-reaches-the-terminal) are refused and the third is
  confirmed: every picture goes through the connection once, compressed with
  zlib, in paced pieces that leave typing alone. Scrolling, folding and window
  splits send no image data, and only a block whose picture changed is sent
  again. Neovim on your machine with its backend on the server (the profiles
  above) draws with shared memory, as it does locally, and only the notebook's
  own output data crosses the link, once.
- **In tmux.** The picture's escapes are wrapped for
  tmux and passed through to the terminal; the picture's cells are plain text
  to tmux, so splits and redraws keep working, and a terminal that attaches
  later (a detach and an attach) is sent the pictures that are on its screen. tmux needs
  `allow-passthrough on` (see Requirements); with it off, jupynvim says so
  once in a line that names the setting and shows the pictures as text until
  it is on.
- **Under mosh.** mosh does not carry Kitty graphics, and no question is
  answered, so after 1.5 seconds jupynvim chooses text mode by itself: every
  picture is half blocks in the terminal's colours, nothing else is written to
  the terminal for a picture, and the rest of the editor works the same.


## Rich outputs and the web engine

Some content only looks right in a real browser: HTML with arbitrary CSS,
diagrams drawn by JavaScript, widgets whose look is their own code. For
that jupynvim has an offscreen web engine. It renders a page to pixels, and
it keeps live views of a page that take the mouse and keys and send a new
frame only when the page changes. A select in a live view opens its list of
options inside the page, where the view shows it. An output that is drawn
this way says so where that output is described; this section is about the
engine itself.

The engine runs in a small helper process, `jupynvim-web`, next to
`jupynvim-core`. Nothing starts with Neovim: the helper starts on the first
render that needs it, serves every render and live view of the session
from that one process, sends nothing while nothing changes, and stops after
`web.idle_exit` seconds with nothing to do. The same render again is
answered from the frame cache without the helper. Typing never waits for
it.

Which engine draws, by platform:

- macOS: the system WebKit (WKWebView); nothing to download. The helper
  runs in the background only: no window, no Dock icon, no menu on your
  screen, and it never takes focus.
- Linux with a display: WebKitGTK (`libwebkit2gtk-4.1`, or 4.0). It draws
  through X11, or on a Wayland session without XWayland on a display of
  its own (it never connects to your compositor). An X display forwarded
  over ssh (`ssh -X`, `DISPLAY=localhost:10.0`) is not used either: there
  WebKitGTK draws on a display of its own too, so no frame crosses the ssh
  connection.
- Linux without a display (ssh, containers): WPE WebKit 2.36 or newer
  (`libwpewebkit-2.0`, 1.1 or 1.0) with WPEBackend-fdo 1.8 or newer, as on
  Debian 12 and 13 and Ubuntu 22.04.
- Anywhere: Chrome, Chromium, Edge or Brave when installed, headless.
- Where none of these runs (Linux or macOS), `:JupynvimWeb install` fetches
  Google's headless Chrome (`chrome-headless-shell`, a pinned version, a
  download of about 100 to 130 MB with `curl`) into
  `stdpath("data")/jupynvim` and checks its SHA-256 before anything unpacks
  or runs it. Until then a render fails at once instead of waiting,
  `:JupynvimWeb status` and `:checkhealth jupynvim` say why, and the first
  render of a session says it once in the message line, naming
  `:JupynvimWeb install`. On a message line too narrow for it, as below 78
  columns with Neovim's default 'showcmd' and 'ruler', it says
  `jupynvim: see :checkhealth jupynvim` instead.

jupynvim bundles no browser engine, and nothing downloads one unless you
run `:JupynvimWeb install`.

Pages see the terminal's real device pixel ratio, so canvases and text stay
sharp on HiDPI screens and a page's `devicePixelRatio` is the one you see.
Static renders have no network access; set `web.network = true` to allow
it. A page without the network (every static render) makes no request and
no DNS lookup, on every engine. Live views may load what their page needs,
unless they are opened without the network. Chrome (Google Chrome,
Chromium or the headless shell) runs with its own network features off
(sign-in, component downloads, form autofill queries, Safe Browsing
lookups, network time, preloading): only the pages' own requests use the
network. It downloads no spelling dictionary either, so where Chrome
brings its own spelling checker (Linux), text boxes are not spell-checked.
Google's update server (update.googleapis.com), which Google Chrome
reports to as it ends, resolves to nothing in the engine's Chrome, so no
page reaches that server either.

On Linux, before the helper first uses WebKitGTK or WPE, it starts that
engine once in a child process to check that it runs on this host, its
browser sandbox included, and keeps the verdict while it runs. An engine
that cannot run here is then a reason in `:checkhealth jupynvim`, never a
crash, and the next engine is tried.

Pages render inside the browser's sandbox on Linux. Some hosts forbid it
(containers without user namespaces, some cluster nodes); there the reason
says the sandbox cannot start and names `web.sandbox = false`, which
renders without it. Set it only for notebooks you trust: with it off, a
browser engine exploit in a notebook's HTML would run as you, without the
browser's isolation. jupynvim never turns the sandbox off by itself.

The `web` options of `setup()`, with their defaults:

```lua
require("jupynvim").setup({
  web = {
    enabled = true,     -- false (or web = false) never starts the helper
    engine = "auto",    -- the system WebKit, else Chrome; "webkit" or "chrome" asks for one only
    path = nil,         -- a jupynvim-web of your own instead of the plugin's
    chrome = nil,       -- a Chrome, Chromium, Edge or Brave (or a list) to try first
    idle_exit = 600,    -- seconds with nothing to do before the helper stops (0: never)
    cache_mb = 96,      -- rendered frames kept in memory
    max_fps = 30,       -- frames a second a live view sends (1 to 240)
    network = false,    -- true lets static renders load from the network
    render_views = 2,   -- pages rendered at once (1 to 8)
    sandbox = true,     -- Linux: render inside the browser's sandbox
  },
})
```

In the environment, `JUPYNVIM_WEB=off` turns the engine off,
`JUPYNVIM_WEB=<file>` runs that helper, `JUPYNVIM_WEB_ENGINE` overrides
`engine`, `JUPYNVIM_CHROME` names the first Chrome to try, and
`JUPYNVIM_CHROME_BASE` points `:JupynvimWeb install` at a mirror laid out
as Google's (`<base>/<version>/<platform>/chrome-headless-shell-<platform>.zip`,
an `https://` mirror or a `file://` directory); the pinned SHA-256 is
checked the same way, and any other scheme downloads nothing.

`:JupynvimWeb status` shows the engine's state in one line (which engine,
its pid, the frame cache), `:JupynvimWeb stop` stops the helper (the next
render starts it again), and `:JupynvimWeb install` fetches headless Chrome
as above. `:checkhealth jupynvim` lists every engine with whether it runs
here and why not. The helper logs to `stdpath("cache")/jupynvim/web.log`;
`JUPYNVIM_WEB_LOG=debug` logs more.

## Concepts

A jupynvim buffer is one Neovim buffer per `.ipynb` file. Cells are line
ranges separated by an invisible marker, `# %%[jupynvim:cell-sep]`,
concealed at runtime. Cell type, execution count, and outputs live as state
on the notebook object. The buffer text contains only what you'd type as
the cell's source.

Cells aren't floating windows or scratch buffers. Splits, marks, motions,
and search all work like a normal buffer. The visual block comes from extmark
virtual text (the top and bottom borders and the blank row inside the frame),
the statuscolumn (the left border) and a decoration provider (the right
border), not from separate windows. A row no mark can reach, such as ghost text
that runs over two row ends, gets a one-cell float over its last cell for as
long as it is on screen.

The Rust backend (`jupynvim-core`) owns the Jupyter connection. One runs on
this machine for every local notebook, and one on each connected remote for
that remote's notebooks. Kernel events flow back as msgpack-RPC
notifications which the Lua side maps to cells.

If the backend process exits unexpectedly, jupynvim starts a new one at once
and reattaches every open notebook from the editor's copy. Unsaved edits and
outputs stay, the kernel restarts (its variables are gone), and a line at the
top of the window says so, in the `JupynvimRestartNotice` highlight group,
which links to the palette's warn color (`WarningMsg` without the library or
with `termguicolors` off). `:w` always saves, even while the backend is down or
a local one stops answering. With a remote notebook's backend down and its host
answering, `:w` writes the file on the remote itself over ssh (one channel,
never a password prompt, through the login host even when a Slurm job is set),
keeping the file's own form, its mode and its links. When the host does not
answer, it makes a local recovery copy, whose path the message names, and the
buffer stays modified. A write that failed stops the rest of the command line
or mapping that asked for it, as any failed write does, so `:w | q!` keeps the
notebook and its edits; a write-all (`:wa`) still writes the other buffers
first, an autosave or a timer that writes it is not stopped by it, and a save
mapping pressed in Insert mode leaves you in Insert mode; asked from Insert,
Replace, Visual or Select mode, its line waits for a key under Neovim's
prompt, as a failed write of a plain file does. A
kernel you stop while the backend restarts stays stopped, and a kernel you
start or pick then is the one that runs; a cell you run after that stop or
start runs on that kernel, or says no kernel is started. An interrupt made
while the kernel restarts cancels the runs still waiting for it (the cells go
idle at once and nothing is said); a cell you run after it runs, and a plain
start made then leaves the restarted kernel alone. When the backend gives no
answer to the kernel's start for 330 seconds, the line at the top of the window
says so and `:JupynvimRecover` restarts the backend.
An `:e!` that cannot read the notebook again leaves it as it was. When it is the
file that cannot be read (a bad merge, say), `:w` leaves that file alone and
`:w!` writes over it.
After three crashes within a minute, or when the backend cannot start,
jupynvim stops restarting it, and `:JupynvimRecover` tries again. When the
connection to a remote machine is gone, run `:JupynvimConnect <alias>` first.
When the Slurm job a backend ran in has ended, run
`:JupynvimUseJob <alias> <jobid>` with a new job first.

When you open a notebook, jupynvim reads the file via the backend
(round-tripping unknown nbformat fields), creates a buffer with
`buftype=acwrite` so `:w` routes through our `BufWriteCmd`, auto-starts the
kernel from the notebook's `kernelspec.name`, and manually attaches LSP.
Neovim's built-in `vim.lsp.enable` callback bails on non-empty `buftype`,
so jupynvim replicates the FileType callback's logic without that guard
and hands each server the kernel's environment, so import resolution
matches the env you'll actually run ([docs/language-servers.md](docs/language-servers.md)).

## Commands

| Command | Description |
|---|---|
| `:JupynvimOpen <path>` | Open a notebook. Also handles `:edit *.ipynb`. |
| `:JupynvimRunCell` | Run the cell under cursor. |
| `:JupynvimRunAll` | Run every code cell in order. |
| `:JupynvimKernel` | Pick a kernelspec from the installed list. |
| `:JupynvimRestart` | Restart the active kernel. |
| `:JupynvimClearOutputs` | Clear outputs from every code cell. |
| `:JupynvimClearCellOutput` | Clear output for the current cell only. |
| `:JupynvimSaveImage [path]` | Save the current cell's image to disk, in the format it has. |
| `:JupynvimDeleteImage` | Delete an embedded image from a markdown cell. |
| `:JupynvimImageMode {placeholder\|kitty\|text}` | Switch image renderer at runtime. |
| `:JupynvimPauseAnimations` | Pause every animated image (GIF, APNG, WebP), or resume them when paused. |
| `:JupynvimRecover` | Restart the backend for the notebooks that lost it (after repeated crashes or a failed start) and reattach them from the editor's copy, keeping unsaved edits and outputs. A backend that gave no answer to a restart's kernel start for 330 seconds is stopped and replaced the same way. |
| `:JupynvimRenderStats` | Show the render and image counters since the last call (renders, terminal writes and their bytes, frames, images uploaded and held by the terminal, its memory, the medium, the cell size, the scale and the colour scheme), then reset them. |
| `:JupynvimReset` | Close every session and reopen every notebook on its own backend. |
| `:JupynvimDebug` | Print buffer/cell/notebook state. |
| `:JupynvimPalette` | Show the color tokens jupynvim draws with and where each came from. |
| `:JupynvimConnect [<alias>]` | Connect to a remote (picker, configured profile, or `user@host`). |
| `:JupynvimOpenRemote <alias>:<path>` | Open a notebook or file on a connected remote (`~`, `~/path` and relative paths resolve against the remote's home; another user's home, `~user/path`, is not expanded, so give its absolute path). |
| `:JupynvimExplorer` | File browser for the active remote tree. |
| `:JupynvimTerm` | Toggle a PTY terminal on the remote (local when not connected). |
| `:JupynvimGrep <alias> <pattern> [<path>]` | ripgrep the remote into the quickfix list. |
| `:JupynvimRemoteCd <path>` | Change the remote working directory. |
| `:JupynvimUseJob <alias> [<jobid>]` | Route the kernel through a Slurm `srun` overlay. |
| `:JupynvimUseLocal` | Point the explorer, terminal and picker keys back at this machine. |
| `:JupynvimDisconnect [<alias>]` | Tear down a remote connection. |
| `:JupynvimWeb {status\|stop\|install}` | The web engine: its state, stop its helper, or fetch headless Chrome where no engine runs. |

## Keymaps

All notebook keymaps are buffer-local. They only exist while you're inside
an `.ipynb`.

A notebook opens in command mode, like VSCode and JupyterLab. `j` and `k`
select whole cells, `dd`, `yy`, `p`, `a` and `b` act on cells, and `u`
undoes the last cell you added, pasted, deleted or moved, and `<C-r>`
redoes it. Enter or `i` edits the selected cell with plain vim, and Esc
goes back. While editing, `j`, `k`, `gg`, `G` and the paragraph and
sentence motions stay inside the cell, and an edit that would join two
cells or delete the boundary between them is taken back. `u` while editing
undoes your last edit, not an output a run wrote, and stops at the last
cell added, deleted or moved. `]c` and `[c` move to the next or previous
cell and keep you editing, and a search, a diagnostic jump or a click that
lands in another cell moves the editing there.

### Cell execution

| Key | Action |
|---|---|
| `<S-CR>` or `<leader>nr` | Run cell and select the next one, or add and edit a new cell at the end. `<S-CR>` works in insert mode too |
| `<C-CR>` | Run cell, stay. Works in insert mode too |
| `<leader>nR` | Run all cells |
| `<leader>nA` or `<leader>nB` | Run all cells above or below |

### Cell editing

| Key | Action |
|---|---|
| `<leader>na` or `<leader>nb` | Add cell above or below |
| `<leader>nd` | Delete cell |
| `<leader>nk` or `<leader>nj` | Move cell up or down |
| `<leader>nm` or `<leader>ny` | Convert to markdown or code |
| `<leader>nc` or `<leader>nC` | Clear current cell output, or clear all |
| `]c` or `[c` | Jump to next or prev cell, in either mode |

### Outputs and images

| Key | Action |
|---|---|
| `<C-j>` or `<C-k>` | While editing, hop between the cell's source and its output, which takes every vim motion. In command mode they move between windows |
| `<leader>nI` | Save current cell's image to file |
| `<leader>nD` | Delete an embedded image from a markdown cell |
| `]i` or `[i` | Jump to next or prev cell with an image |
| `<leader>no` | Show all of an output cut at `max_output_lines`, or cut it again |
| `<leader>nO` | Hide a cell's whole output, plots included, or show it again |
| `<leader>nl` | Set how many lines of a cell's output show. It asks for the number |
| `gx` | Open the link under the cursor |

A long output shows its first `max_output_lines` lines and its last 5, with
a marker between them. `<leader>nl` gives one cell its own number, and
`<leader>no` then toggles between that and every line. All of these change
only the view. The `.ipynb` keeps every output and the notebook isn't marked
modified. A hidden output and a cell's own number stay when the cell runs
again, while a new run cuts an expanded output back. A notebook you save
reopens with its outputs shown the same way, unless the file changed since.

### Kernel control

| Key | Action |
|---|---|
| `<leader>nK` | Pick kernel |
| `<leader>ns` or `<leader>nS` | Start or stop kernel |
| `<leader>ni` | Interrupt kernel |
| `<leader>nx` | Restart kernel |
| `<leader>nL` | Force re-render |

## Scripts and the kernel API

jupynvim stays notebook-first. A `.py`, `.jl` or `.R` file gets no REPL and no output under its lines, as in VS Code, whose Jupyter extension runs a script's `# %%` cells, a selection or the whole file in a separate Interactive Window and never shows output inside the script. For scripts, jupynvim gives you a kernel API instead: `require("jupynvim.api")` starts a kernel from any buffer, or reaches the kernel an open notebook owns (local or on a remote), runs code and hands you its outputs as they arrive, with completion, inspection, interrupt, restart and the kernel's state. It runs code and nothing else: it edits no notebook, buffer or file, draws nothing and adds no keymap.

A recipe of under thirty lines of config binds send-line, send-selection and send-cell (the lines between `# %%` markers) to that API and prints the results into a scratch buffer. It is yours to copy and change, and jupynvim owns none of its keymaps.

- [docs/api.md](docs/api.md): the kernel API, its version, options, events and outputs.
- [docs/scripts.md](docs/scripts.md): the recipe, with how to aim it at one notebook, a kernel of its own, Julia, R and a remote buffer.
- [docs/language-servers.md](docs/language-servers.md): how a notebook reaches each of the seven language servers, the root, the kernel's environment, edits in command mode, remote notebooks and troubleshooting.
- [docs/PROTOCOL.md](docs/PROTOCOL.md): the backend's wire protocol, generated from its source, for a client that is not Lua.

## Configuration

```lua
require("jupynvim").setup({
  -- Verbosity for both the Rust backend and the Lua frontend.
  log_level = "info",  -- trace, debug, info, warn, or error

  -- How code-cell outputs and embedded markdown images are rendered.
  --   "placeholder" uses the Kitty Unicode placeholder protocol. The image
  --                 is anchored to buffer text and stays put when scrolling.
  --                 Animated images play by colour swaps in this mode.
  --   "kitty"       uses direct kitty placement. Lives at fixed screen
  --                 coordinates and doesn't follow scroll. Animated images
  --                 play in replace mode here (see Limitations).
  --   "text"        draws half blocks in the terminal's colours. It is
  --                 chosen on its own on a terminal other than kitty
  --                 and Ghostty (see Images).
  image_renderer = "placeholder",

  -- Caps on an inline image's size in terminal cells (rows x cols). nil, the
  -- default, sets none: an image shows at its natural size, scaled down to
  -- the window's text width and to at most 297 rows. A number caps it
  -- further.
  image_rows = nil,
  image_cols = nil,

  -- CSS pixels to device pixels for images: at scale 2 an image 640 CSS
  -- pixels wide covers 1280 device pixels. "auto" asks macOS for the scale
  -- of the display the terminal is on and takes 1 elsewhere; a number sets
  -- it.
  image_scale = "auto",

  -- The terminal's image memory in MB. nil takes its default, 320 MB for
  -- Ghostty and for kitty. jupynvim stays under 80 % of it, freeing the
  -- images farthest from the windows first.
  image_memory_mb = nil,

  -- Fonts for SVG images (see Images). true downloads the face a script
  -- needs the first time an SVG uses it; false never downloads anything.
  fetch_fonts = true,

  -- How many lines of an output show. A longer one shows its first
  -- max_output_lines lines and its last 5, with a marker between them, and
  -- <leader>no expands it. <leader>nl sets another number for one cell. The
  -- .ipynb keeps everything. 0 renders all of it.
  max_output_lines = 500,

  -- The in-process library, libjupynvim, runs heavy work on worker threads
  -- inside Neovim, never on the UI thread. It is optional: the editor works
  -- without it, and of the images only PNG shows. enabled = false never
  -- loads it; native = false is the same. path = "<file>" loads a library
  -- you built instead of the one in core/target/release, next to
  -- jupynvim-core; ~ and $VARS in it are expanded, and a relative path is
  -- taken from the current directory when the library first loads.
  -- workers = 0 picks one less than the CPU count, at least 1 and at most
  -- 4; workers = N runs N threads, 1 to 64 (a larger N runs 64).
  -- In the environment, JUPYNVIM_NATIVE=off turns it off and
  -- JUPYNVIM_NATIVE=/path/to/libjupynvim.so loads that file, even with
  -- enabled = false.
  native = {
    enabled = true,
    path = nil,
    workers = 0,
  },

  -- The colors jupynvim draws with are derived from your colorscheme (see
  -- Colors below). A token set here wins over what the colorscheme gives, for
  -- example palette = { fill = "#1c1f31" }; canvas is the background they are
  -- drawn on, which is otherwise Normal's background or, when Normal has
  -- none, the terminal's own. :JupynvimPalette lists every token and where it
  -- came from.
  palette = {},

  -- Override the path to the jupynvim-core binary. Auto-detected from the
  -- plugin directory if unset.
  core_path = nil,

  -- Per-action keymap overrides. A string replaces the default lhs, a table
  -- sets the lhs and the mode, and `false` disables the binding. The full
  -- action list lives in lua/jupynvim/notebook/keymaps.lua. <S-CR> and
  -- <C-CR> are bound in normal and insert mode; a replacement that starts
  -- with a printable key, like a space leader, stays out of insert mode
  -- unless you pass `mode`, so typing that key in a cell never stalls.
  keymaps = {
    -- example: rebind run-and-advance, in normal mode only as noted above
    -- run_advance = "<leader>jr",
    --
    -- example: rebind run-and-stay and pick its modes yourself
    -- run_stay = { mode = { "n", "i" }, lhs = "<C-s>" },
    --
    -- example: disable move-cell-up
    -- move_up = false,
  },

  -- Skip the entire default keymap set if you want to bind everything yourself.
  disable_default_keymaps = false,

  -- Walk up from the notebook's directory to find a `.venv/bin/python` (or
  -- `.venv/Scripts/python.exe` on Windows) and use it as the kernel
  -- interpreter when ipykernel is installed there. A Pixi project's default
  -- env (`.pixi/envs/default`, with `python.exe` at the env root on Windows)
  -- is used the same way when there is no venv beside it. Bypasses needing
  -- to register a per-project user kernel. Set false to use only registered
  -- kernelspecs.
  auto_venv = true,

  -- LSP servers to skip on jupynvim buffers, by the name of their config.
  -- Every server your configuration names for the notebook's language
  -- attaches, each shown the notebook in the form it understands, so list
  -- one here only when you do not want it on notebooks (it still attaches
  -- to your source files).
  lsp_blocklist = {},

  -- How long, in milliseconds, a Julia or R notebook's language servers
  -- wait for the kernel's own Julia or R to name its project and libraries.
  -- A probe that runs longer is stopped and the server starts without them
  -- (one warning in the log). Raise it where a first start of Julia or R is
  -- slow (a network home, a cluster's module). A number of at least 1, a
  -- fraction dropped; any other value is refused: the default stays and
  -- :checkhealth jupynvim says why.
  lsp_env_timeout_ms = 10000,

  -- Restore animated (smooth) scrolling inside notebook buffers. Off by
  -- default so cell navigation is one-shot and frames stay aligned. Set true
  -- if you use snacks.scroll and want it back in notebooks.
  smooth_scroll = false,

  -- Named remote profiles for :JupynvimConnect / :JupynvimOpenRemote. Key is
  -- the alias; value is the connection spec.
  remote = {
    -- cluster = {
    --   host = "user@cluster.example.edu",  -- or an ~/.ssh/config Host
    --   core_path = "~/.local/bin/jupynvim-core",
    --   -- ssh_args = { "-J", "jumpbox" },
    --   -- dev_core = true,  -- upload your own build, not the signed release
    --   -- local_core = "~/builds/jupynvim-core",  -- or upload the binary at this path
    -- },
  },

  -- Borrowed only while a remote session is active. If you already have a
  -- mapping for one of these, jupynvim takes it on connect and gives it back
  -- exactly on disconnect; if you don't, it stays bound and falls back to the
  -- local equivalent. Set a group to {} to leave those keys alone entirely.
  explorer_keys     = { "<leader>e" },  -- remote tree at the project root
  explorer_cwd_keys = { "<leader>E" },  -- remote tree at the remote cwd
  terminal_keys = { "<c-/>", "<c-_>" },           -- toggle a remote PTY
  pick_keys = {
    files = { "<leader>ff", "<leader><space>" },
    grep  = { "<leader>/", "<leader>sg" },
  },
})
```

## Images

`libjupynvim` does the work on an image: it decodes it, resizes it to the
pixels it will cover and makes the escapes for the terminal, on worker
threads, so the UI thread does not wait for the heavy part, and no converter
program is started. `:checkhealth jupynvim` shows what it found (the image
kinds it runs, the terminal's cell size, the display scale, the colour
scheme, the medium and the terminal's memory), and `:JupynvimRenderStats`
counts what was written.

### What shows

PNG, JPEG, GIF, WebP, BMP and SVG, from a kernel's outputs, from a stored
notebook and from a markdown cell's `data:` URI. GIFs, APNGs and animated
WebPs play (see Limitations). A PNG or JPEG of more than 64 million pixels is
read in a separate process that keeps at most twice the size it is shown at,
up to a billion pixels; a GIF, WebP or BMP over 64 million pixels shows one
line that says so.

### Size

An image shows at its natural size: the width and height the output's
metadata gives for its type, else its pixels, taken as CSS pixels and
multiplied by `image_scale`. It is scaled down, never up, to fit the window's
text width, `image_cols`, `image_rows` and 297 columns and rows (the most the
placeholder protocol can address), and drawn at the terminal's own pixels. The
terminal's cell size is read at start, on resize and when the window gets
focus, so an image covers whole cells without being stretched. On macOS
`image_scale = "auto"` is the display's scale, asked at start and when the
window gets focus, and remembered for each terminal in
`stdpath("state")/jupynvim/cells.json` together with its cell size, so the next
open lays its images out at the scale they will have.

### How an image reaches the terminal

When a terminal first shows Neovim, jupynvim asks it three questions in one
write, one for each way below, and every upload takes the first of them that
the terminal confirmed, once every way before it has been answered with a
refusal or has run out of time. Next to the questions it asks the terminal for
its name (XTVERSION).

1. Shared memory: the terminal opens an object the library made and reads the
   picture from it. About 100 bytes go through the terminal however big the
   picture is.
2. A temporary file, for a terminal that reads files but not shared memory:
   the same, through a file in `$TMPDIR` (else `/tmp`) that the terminal
   removes.
3. Directly: the picture compressed with zlib and sent through the terminal's
   own stream, in chunks, each wrapped for tmux when Neovim runs inside it.
   Over ssh the terminal cannot open the server's memory or files, so this is
   what a server gets, with no setting. The question is a one-pixel
   transmission, which a terminal that draws images takes.

Which terminal this is decides whether anything is drawn at all, because an
answer to a question does not say that the terminal draws pictures from
Unicode placeholders (WezTerm and Konsole answer yes and draw none). jupynvim
takes the name from, in this order:

- Inside tmux, the terminals of the clients that show the pane (tmux answers
  XTVERSION itself, so its answer says nothing of the terminal).
- Outside tmux, the terminal's own XTVERSION answer once it came: a name with
  `ghostty` in it, or one that starts with `kitty`, is such a terminal, and
  any other name is another terminal.
- Until then, and where the terminal gives no answer, the environment:
  `TERM_PROGRAM` or `TERM` naming Ghostty or kitty, or `KITTY_WINDOW_ID` or
  `GHOSTTY_RESOURCES_DIR` set, names one. Another terminal is named by
  `TERM_PROGRAM` (`Apple_Terminal`, `iTerm.app`, `vscode`, `WezTerm`,
  `WarpTerminal`, `Hyper`, `Tabby`), `LC_TERMINAL=iTerm2`, `WEZTERM_PANE`,
  `KONSOLE_VERSION`, `VTE_VERSION`, `WT_SESSION`, `ALACRITTY_WINDOW_ID`,
  `TERMINAL_EMULATOR=JetBrains-JediTerm`, or a `TERM` of `linux`, `vt100`,
  `vt220`, `dumb`, `alacritty`, `foot`, `wezterm`, `cygwin`, `rxvt*`,
  `eterm*`, `konsole*` or `putty*`. GNU screen (`STY` set, or a `TERM` of
  `screen*` outside tmux) takes escapes of this kind as commands of its own
  and is never written to.

A terminal the environment names as another one is not asked anything, and
nothing is written to it: its images are half blocks at once. A terminal that
names nothing is asked, and drawn on once it confirmed a way to read and named
itself Ghostty or kitty.

Text mode is chosen, whatever else is true, when the terminal is another one
(at once, or as soon as its XTVERSION answer names it), when it refuses all
three questions, when 1.5 seconds pass and no question was confirmed, or when a
question was confirmed and the terminal had still not named itself by then.
Inside tmux, nothing at all back while tmux names every terminal Ghostty or
kitty is a question lost on its way, not a terminal without pictures: direct
transmission until it is answered (see the tmux paragraph of Requirements).
An answer that comes after the limit still counts: text mode becomes pictures
when the terminal then confirms a way, so a slow link shows half blocks for a
moment and the pictures once its answers arrive. Neovim 0.11 hands the editor
no answer to an escape of this kind, so there the first two questions are
confirmed by the terminal reading the object or the file, and the direct one is
taken at the limit when neither was read and the terminal is Ghostty or kitty.
A terminal that attaches later (`:detach` and `nvim --remote-ui` from another
window) is asked again. `:checkhealth jupynvim` and `:JupynvimRenderStats` say
whether pictures are drawn, the medium, the name taken for the terminal and
why, and a `User JupynvimGraphics` event (data: `graphics`, `medium`) fires
whenever that changes.

Shared-memory objects are named `/jnv<pid>_<n>` and files
`tty-graphics-protocol-jnv<pid>_<n>`, with the process id and a counter
written in hex. Both are private to you (mode 0600) and removed by the
terminal when it has read them. One it has not read within 10
seconds goes too, and so does every one when Neovim exits.

A large direct upload goes in paced pieces, so that it does not hold back what
you type. On Neovim 0.12 the stream is cut after the end of a chunk, and each
piece is followed by a status request that the terminal answers once it has
read the piece; the next piece goes when the answer comes. What is written and
not yet read starts at 64 KB, doubles when an answer comes within 100 ms and
halves when one takes over 200 ms (between 64 KB and 2 MB), so keys typed
during a 2 MB upload over a 1 MB/s link are echoed about a tenth of a second
after the same typing with no upload, where one write would hold every key
back for as long as the link needs for the whole picture. Inside tmux 3.2 or
later the request is passed through, so that the terminal answers it and not
tmux (measured on tmux 3.2a, 3.3a and 3.5a; an earlier tmux is asked with the
plain request, which tmux answers itself, so there the pieces are paced by
tmux's reading and not by the terminal's), and one follows the last piece of
each round, what the window takes at once, rather than every piece: tmux hands
the answer to whichever pane has the focus when it comes, so a focus that
moves to another pane hands that pane at most one. The request then in flight
counts as lost, and the upload goes on with the plain request until the
editor's pane has the focus again. Nothing else is written between the
first chunk of a picture and its last: what is asked meanwhile waits behind it,
and an upload that is cut off (Neovim quits, is suspended or is detached, the
tmux pane is hidden, or the image is freed) is closed in the terminal and sent
whole again later. Neovim
0.11 writes such an upload in pieces of 16 KB, one for each turn of its main
loop.

An image is uploaded once and kept by the terminal, so scrolling, folding and
splitting windows move text, not pixels. A hidden output (`<leader>nO`) keeps
its pictures in the terminal as far ones (an animation among them stops), so
showing it again sends nothing unless they were freed meanwhile. With
`image_renderer = "kitty"` outside tmux, which places each picture at a
screen position where it would stay, a hidden output frees its pictures,
and showing it again uploads them again. jupynvim
uploads an image when its cell is in a window or within a window's height of
one, and keeps under 80 % of the terminal's memory (`image_memory_mb`, about
320 MB for Ghostty and kitty): above that it frees the images farthest from the
windows first, never one in view, and uploads them again when their cell comes
back. The images in view are prepared and sent before any near one.

A terminal that attaches later (`:detach` and `nvim --remote-ui` from another
window) and a change of the terminal's cell size (a font size change) each
upload the images in view again, then the ones near a window, and none of the
far ones until they come near; a resize or the focus coming back that leaves
the cell and the size of every image as it was sends nothing.

### Text mode

`image_renderer = "text"` draws an image as half blocks, the picture's two
pixels of each cell as the block's foreground and background, over the editor's
background. It keeps both pixels of every cell: in their exact colours while
Neovim has highlight groups for them, in 16 steps a channel beyond that, and,
for a cell Neovim has no highlight group left for (a session close to Neovim's
20,000 groups), as a block character without colour, the shape the cell holds
(an edge, a line) or its tone (a shade or a full block). An animation shows its
first frame. The renderer is chosen on its own on a terminal other than kitty
and Ghostty (WezTerm, mosh, a plain xterm, GNU screen), and on one that gives
no answer to the questions of the section above within 1.5 seconds. With
`image_renderer = "text"` the terminal is not asked anything at all.
`"chafa"` is the old name of `"text"`, still accepted.

### SVG

An SVG is drawn as a browser draws it, in the colour scheme's side: dark when
the canvas jupynvim draws on is dark (the colorscheme's background, with a
luminance under 0.179; without one, the `background` option), so
`prefers-color-scheme`, `light-dark()` and `color-scheme` in the file take
their dark side, and light otherwise. A change of colour scheme draws it
again. A file that takes more than 9 seconds or 768 MB to draw, or has more
elements or nesting than the limits allow, shows one line that says so.

SVG text uses the faces a browser on the machine would: the system's on
macOS, the answers of fontconfig on Linux. Where the machine has no sans,
serif or monospace face the library's own are used (Noto Sans, Noto Sans
Mono and Liberation Serif, which has the metrics of Times New Roman), and Noto
Sans for Arabic and Hebrew ships with it too. Text in a script no face of the
machine or of these has (Chinese, Japanese, Korean, emoji and the Indic, South
East Asian, Georgian, Armenian and Ethiopic scripts) is drawn as boxes until
its face is fetched. With `fetch_fonts = true`, the default, jupynvim downloads
the face the first time an SVG needs it (one file of 18 KB to 16 MB, fetched
with `curl`, checked against a SHA-256 pinned in the plugin and kept in
`stdpath("data")/jupynvim/fonts`); with `false` it downloads nothing.
`:checkhealth jupynvim` lists what was fetched and why a fetch failed.

### Opening a notebook full of plots

A notebook with many images opens about as fast as one without. The backend
sends each image of an output as a stand-in, its size and a reference, in
place of its bytes; the editor lays the cells out at once, and asks for an
image's bytes when its cell is in or near a window, one request at a time. It
lays out at the cell size and scale it remembers, or 10 by 20 pixels and 1 the
first time ever, and draws the images again when the terminal's own answer
differs. The notebook on disk and `:w` are unchanged: a saved notebook holds
every image, and `:JupynvimSaveImage` fetches the bytes of one that was not yet
needed. A backend that predates stand-ins sends the bytes at once, as before.

### Without libjupynvim

A PNG shows, sized from its header and sent as the PNG it is; an APNG shows
its first frame. A JPEG, GIF, WebP, BMP or SVG shows one line in place of the
picture, which names its type:
`[jpeg image: needs libjupynvim, see :checkhealth jupynvim]` for a JPEG and
`[svg+xml image: needs libjupynvim, see :checkhealth jupynvim]` for an SVG.
In text mode every image, a PNG too, shows that line.

## Colors

jupynvim derives the colors it draws with from your colorscheme, so that what
it adds to the editor sits among your own colors and not in a theme of its
own. It works with 35 color tokens (text, fill, edge, heading, link, inline
code, task and alert colors, and so on). For each token it uses the first of
these that has a color:

1. Your `palette` setting.
2. The colorscheme's Neovim highlight groups (`Normal`, `Comment`,
   `@markup.heading`, `DiagnosticError`, and the like).
3. The colors of the colorscheme's VS Code port, when it is a known one. A
   port is found by the colorscheme's name. These names have one whatever
   `background` says: `tokyonight-storm`, `tokyonight-night`,
   `catppuccin-mocha`, `catppuccin-latte`, `dracula`, `nord`, `kanagawa-wave`,
   `github_dark`, `github_dark_default`, `github_light`,
   `github_light_default`, `onedark_vivid`, `onedark_dark`, `rose-pine-main`
   and `rose-pine-dawn`. With a dark `background`, `onedark`, `kanagawa` and
   `vscode` (VS Code's Dark+) have one. In the light or dark kind that
   `background` says, `gruvbox`, `rose-pine`, `everforest` and `solarized`
   have one. Any other name or variant (`tokyonight-moon`,
   `catppuccin-frappe`, `kanagawa-dragon`, and so on) has no port and takes the
   other three steps.
4. VS Code's own defaults for a dark or a light theme.

Then a few rules keep the result readable on any background. A translucent
color is flattened over the real background, as VS Code does. A fill too
close to the background is moved until it shows. A text color below 4.5:1
contrast with its background is made darker or lighter until it reads.

The names of the tokens, which `palette` accepts: `canvas`, `text`,
`text_muted`, `comment`, `fill`, `lifted`, `edge`, `track`, `thumb`, `accent`,
`heading_h1_h3`, `heading_h4_h5`, `heading_h6`, `math`, `link`,
`inline_code_fg`, `inline_code_bg`, `task_checked`, `task_unchecked`,
`alert_note`, `alert_tip`, `alert_important`, `alert_warning`, `alert_caution`,
`ok`, `info`, `warn`, `error`, `selection_border_command`,
`selection_border_edit`, `selected_bg`, `mark_bg`, `kbd_bg`, `kbd_border`, and
`quote_bar`.

The background everything is drawn on is `Normal`'s. When the colorscheme
leaves `Normal` transparent, it is the terminal's own background, which
jupynvim asks the terminal for (OSC 11) once Neovim has started, and reads
whenever the terminal tells it (a terminal that reports a change of theme
makes Neovim ask again, and jupynvim reads the answer). A terminal chain that
reports no change (tmux 3.5, for one) tells nobody, so jupynvim asks
again each time `background` changes: that is when a changed terminal shows,
and until then the color from the last answer is the one in use. Neovim sets
`background` from every answer the terminal gives, and jupynvim does not let
its own questions do that: nothing is asked before Neovim has started, so
that a `background` you set in your config stays, and while a question is in
flight (the first one, right after start-up, included) Neovim's handler is out
of the way; any answer that is not the answer to jupynvim's question still
reaches it. So a `background` you chose that the terminal does not share, in
your config or right after Neovim has started, for example a light
colorscheme in a dark terminal, is left as it is. The question asked at
start-up does not redraw the screen, nor does any question while messages wait
for Enter, so the messages of the start-up (a plugin that failed to load, a
warning) show as they do without jupynvim. An opaque colorscheme never
needs the terminal's color, and nothing is asked then. Where the terminal does not answer, for
example over mosh, set the canvas yourself:

```lua
require("jupynvim").setup({
  palette = { canvas = "#1e1e2e", fill = "#313244" },
})
```

The palette is derived again when you change the colorscheme or `background`.
`:JupynvimPalette` lists every token, its color, and where it came from, and
`:checkhealth jupynvim` reports the colorscheme, the background, where the
canvas came from, and any setting that was ignored. The palette needs the
in-process library (see Requirements); without it, colors stay as they are.

### Terminal colors in outputs

Kernels color their output with escape codes: IPython tracebacks, `printstyled`
in Julia, the cli package in R, rich and tqdm in Python. jupynvim draws those
colors and removes every other escape sequence (cursor movements, window
titles, hyperlinks), so no `^[` shows. Bold does not turn a color into its
bright form. A backspace takes the character before it, which is what a spinner
or a counter means by it, and other control characters such as a bell are
removed, so `!pip install` and `!7z` read as they do in a terminal.

The 16 colors (0 to 7 and their bright forms 8 to 15) are your terminal's own,
so an output looks as it does in the terminal. For each of the 16, the first of
these that has a color is used:

1. Your own definition of the group: `:hi JupynvimAnsi1 guifg=#ff5555` sets
   color 1 (red), and the outputs on screen follow at once; the groups are
   `JupynvimAnsi0` to `JupynvimAnsi15`. A colorscheme that clears highlights
   clears this one too, so set it in a `ColorScheme` autocommand if you change
   colorschemes. Without `termguicolors` the outputs take the nearest terminal
   color, or the `ctermfg` you set.
2. The terminal's answer to OSC 4. jupynvim asks for each of the 16 colors once
   Neovim has started, and only with `termguicolors` on, in a terminal UI. A
   terminal that does not answer a question within 200 ms leaves that color to
   the next step. Inside tmux, tmux answers only for the colors set with its
   `pane-colours` option.
3. The colorscheme's terminal colors (`g:terminal_color_0` to
   `g:terminal_color_15`).
4. VS Code's default terminal colors for a dark or a light background.

Colors 16 to 255 are the standard 256-color values, and 24-bit colors are drawn
as they are. Without `termguicolors`, the terminal draws the 16 colors itself,
the other colors come out as the nearest color the terminal has, and dim is not
shown. Output colors need the in-process library (see Requirements); without
it the escape codes are removed and the text is plain.

## How the LSP integration works

No language server ever sees a notebook buffer's own rows, which hold cell
source next to separators, outputs and Markdown. Each server is told the
notebook in the form it understands. A server without notebook support gets
a code view: a document with the buffer's rows, in which everything that is
not the source of a code cell is blank, and the IPython lines a parser
cannot read (`%magic`, `!shell`, `obj?`) are blank, so a sentence in a
Markdown cell cannot become a syntax error. The view is sent again only when
code changes: outputs drawn since (a cell that prints) send the server
nothing, so it keeps the rows of the last change of code, and every row
between it and the notebook is moved between those rows and the rows now.
A server whose `notebookDocumentSync` names the notebook
(Astral's `ty`, ruff) gets the LSP notebook protocol with one document per
code cell, in document order; its positions and answers move between the
cell and the buffer row. Whatever a server says, in a request about the
notebook or about another file, is placed on the notebook's rows, and what
cannot be placed exactly is left out. Julia's and R's servers read only
`.jl` and `.R` names, so each is shown the code view as `<notebook>.ipynb.jl`
or `<notebook>.ipynb.R` next to the notebook, and nothing it says carries
that name back.

A server starts in the notebook's own project, with the kernel's
environment: the interpreter for the Python servers, the project and
`JULIA_LOAD_PATH` for Julia, the library paths for R. It attaches at the
open or as soon as it is enabled, and edits it makes (rename, code actions)
apply in cell command mode and change code rows only: a whole-text result (a
formatter's, conform's, a language server's formatting) is written back to
each cell by anchors it carries, or not applied at all with one warning, never
placed by a guess. `:w` fires `BufWritePre` and `BufWritePost` as a file write
does, with the hooks of your setup limited to the code rows. A notebook has one
client per server. [docs/language-servers.md](docs/language-servers.md)
has the details, the table of the seven servers, how each is installed and
set up, and what to check when one does not behave.

Treesitter is also restricted to code-cell byte ranges via
`set_included_regions`. Same problem space, different fix point.

Kernel completion and hover come from a second, virtual LSP. A
Lua-defined `vim.lsp.start` config forwards `textDocument/completion` and
`textDocument/hover` to the running kernel over msgpack-RPC, so standard
LSP clients see kernel matches and docstrings as plain LSP results.

## Architecture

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

`libjupynvim` makes the Kitty graphics escapes for inline images (it
decodes the image, resizes it to the pixels it will cover, and wraps the
escapes for tmux when needed), and the Lua frontend hands them to Neovim's UI
with `nvim_ui_send` (Neovim 0.12+), which writes them to the terminal between
its own screen updates; the backend does not write to the terminal then.
Neovim 0.11 has no such call; there the escapes go out on Neovim's stderr
channel, or from the backend when Neovim's stderr is not a terminal.

The Lua side hijacks `*.ipynb` via `BufReadCmd`, renders cells with
virtual-line borders, asks the library to prepare each image when its cell
is in or near a window, writes what comes back to the terminal, drives
animations on a `vim.uv` timer that changes a highlight group's colour, and
owns keymaps and commands.

The Rust backend runs one async task per ZMQ socket so `send` and
`recv` don't conflict, HMAC-SHA256 signs every message, parses and
serializes `.ipynb` (nbformat v4) preserving unknown fields, routes
iopub events to cells via `parent_msg_id`, and opens a notebook with
each image output as a stand-in (its size and a reference) in place of its
bytes, which it sends when the editor asks for them (`output_bytes`).

Rust computes and Lua paints. `libjupynvim` is a Rust library that Neovim
loads into its own process through LuaJIT's FFI. Heavy work runs on its
worker threads; queuing a job takes no lock unless a parked worker has to
be woken, so the UI thread does not wait for workers that are busy. A
finished batch writes one byte to a pipe that Neovim's
event loop watches, so results reach Lua on the main loop as soon as they
are ready, with no timer. Documents are passed by pointer rather than
copied, and large results are read in place instead of being decoded on the
UI thread, which is left to paint.

### Remote (SSH)

When connected to a remote, the same picture splits across the link. Neovim
and the Lua frontend stay local; only `jupynvim-core` runs on the remote,
spawned over `ssh` with msgpack-RPC tunneled through its stdio.

```
  Neovim + Lua frontend (local)
           |
           |  msgpack-rpc over ssh stdio (one multiplexed connection)
           v
  jupynvim-core (remote)  ->  ZMQ  ->  ipykernel (remote)
```

Files are read and written through the backend over the same channel
(`jupynvim://<alias>/<path>`). Images are drawn on this side by the local
library, from bytes that cross the link once, when their cell nears a
window; the terminal is local, so it reads them from shared memory.

## Logs

Backend logs to `~/Library/Caches/jupynvim/core.log` on macOS and
`$XDG_CACHE_HOME/jupynvim/core.log` elsewhere. Set `JUPYNVIM_LOG_DIR` to
write `core.log` to another directory. Set `JUPYNVIM_LOG=debug`
for verbose output. The Lua frontend logs to
`vim.fn.stdpath("cache") .. "/jupynvim/lua.log"`, and that is the log a notice
ending in `see the log` means: it has the whole reason, and the whole story
around it, which `:messages` (where a shortened notice's whole line is)
does not. When the backend exits unexpectedly, the exit line in `lua.log`
names the signal that ended it, and a panic is written to `core.log`. The
web engine's helper logs to `web.log` beside `lua.log`
(`JUPYNVIM_WEB_LOG=debug` for more).

`core.log` and `lua.log` are capped at 5 MiB. When a write would take a
log past the cap,
its newest lines (up to 5 MiB) move to `core.log.1` or `lua.log.1` and the
log starts over, so a log and its `.1` file take about 10 MiB at most
together. A single line holds at most 65536 bytes; a longer one is cut and
ends with `[cut <n> bytes]`. New log files are readable and writable by you
only (mode 0600). A log path that is not a regular file (a named pipe, a
directory, a device) is left alone, and nothing is logged there.

## Runtime files

Each kernel's connection file is written to a runtime directory only you
can access: `jupynvim` inside `$XDG_RUNTIME_DIR` when that is a private
directory of yours (no group or other access), otherwise `jupynvim` inside
Jupyter's runtime directory (`$JUPYTER_RUNTIME_DIR`, else `runtime` in
Jupyter's data directory: `$JUPYTER_DATA_DIR`, else `~/Library/Jupyter` on
macOS and `$XDG_DATA_HOME/jupyter` or `~/.local/share/jupyter` elsewhere),
otherwise `jupynvim-<your uid>` in the system temp directory (`$TMPDIR`
when set). Set `JUPYNVIM_RUNTIME_DIR` to an absolute path to use `jupynvim`
inside that directory instead; the directory itself is left as it is (when
it does not exist, it is made with mode 0700, as is every missing directory
above it). In a directory with the sticky bit that others can write to, such
as `/tmp`, the name is `jupynvim-<your uid>`.

A directory is used only when it and every directory above it can be
written to only by you or root: one your group can write to is skipped,
even when you are its only member, while one with the sticky bit is fine.
On macOS access control lists count too: a directory with an entry that
lets anyone but root add or delete entries in it is skipped, an entry
naming you included (it adds nothing to the mode; on Linux a POSIX ACL
entry that lets someone write shows in the mode; NFSv4 ACLs are not read).
A directory that cannot be used is skipped for the next one, and `core.log`
says why. Directories are created with mode 0700 and files with mode 0600,
and a runtime directory of yours (`jupynvim` or `jupynvim-<your uid>`) that
already exists with group or other access is set to 0700, also one inside
`JUPYNVIM_RUNTIME_DIR`. On macOS the runtime directory keeps no access
control list entry but root's, so nothing in it inherits one.

A kernel's file is removed when the kernel stops, and the backend's
directory when the backend exits. A backend that starts a kernel also runs
one small helper process, `jupynvim-core --guard`, which stops that
backend's kernels and removes its directory when the backend ends without
doing so itself (for example when it is killed). When the backend and the
helper are both killed, the files they leave are removed the next time
jupynvim starts, but not the kernels: ipykernel exits by itself about a
second after its backend is gone, while other kernels (IJulia, IRkernel, a
kernel started by a wrapper script) keep running until you stop them. In a
runtime directory shared by several machines, such as a cluster home
directory, a directory another machine left is removed once nothing in it
has changed for a week; on a file system without working file locks it
stays until you remove it. A remote backend does the same on its host.

ipykernel picks its own ports and writes them to the connection file; other
kernels get ports reserved for them. jupynvim tells ipykernel apart by its
command line. A kernel taken for ipykernel that never writes its ports back
fails to start after 5 minutes: add `"jupynvim": {"ports": "reserved"}` to
the `metadata` of its `kernel.json` (`"kernel"` does the opposite).

Any kernel that is not ready 5 minutes after it was started fails to start,
and its processes are stopped. If a kernel's first start takes longer, as a
first IJulia start that precompiles its packages can, run that step once
outside jupynvim (for IJulia, `julia -e 'using IJulia'`). A kernel's own
process must keep running while the kernel runs: a launcher that starts the
kernel in the background and exits (a daemonizing wrapper script,
`docker run -d`) makes the start fail with
`kernel '<name>' exited during start`; run such a launcher in the
foreground instead (`exec` in a wrapper script, `docker run` without `-d`).

## Limitations

Pictures need kitty or Ghostty. Any other terminal gets the half blocks of
text mode (see Images), which keep an image's layout and colours but not its
sharpness.

Ghostty 1.3 doesn't implement the Kitty animation protocol, so jupynvim plays
an animated image (GIF, APNG, animated WebP) itself. In swap mode, which is
the one an animation plays in unless it is too big (see replace mode below),
every distinct frame is uploaded once, as an image of its own, and each tick
sets the colour of one highlight group to the id of the frame that is due,
which moves the placeholder cells to that frame. A tick is one highlight
change: no image bytes, no text changed, no render. So nothing is sent while
the animation plays, typing waits behind no frames, and Neovim 0.11 keeps the
animation's rate while the screen redraws nonstop (scrolling, typing). Frames
follow the animation's own clock: each one shows for its delay, counted from
when the animation started (a delay of 10 ms or less plays at 100 ms, as
browsers do), so a late tick never slows the animation down. An animation out
of view runs no timer and sends nothing; it picks up where its clock is when
it comes back. The price is the terminal's image memory, one image per
distinct frame: frames that repeat share one.

Replace mode plays an animation by sending each frame as it comes due,
replacing the one before. jupynvim uses it when the frames would not fit in
the terminal's image memory (the memory, less the other images in view and
16 MB; `image_memory_mb` sets it), and with `image_renderer = "kitty"`, where
there is no placeholder cell to recolour. It is cheap and works everywhere,
but consumes a small amount of CPU while playing. A GIF in replace mode
scrolled out of view sends nothing. On Neovim 0.12, when the terminal reads
frames slower than a GIF plays (a slow link, a large animation), frames are
skipped instead of queued, so what you type waits behind at most 64 KB of
frames, or one frame when a frame is larger: about a second on a 60 KB/s
link, a fifth of a second for 115 KB frames on a 600 KB/s one
(`:JupynvimPauseAnimations` stops it); with two terminals attached
(`nvim --remote-ui`), the slower one sets the pace.

What goes direct (every frame in replace mode, and every upload on a link
whose terminal reads neither shared memory nor files, as over ssh) goes out
only as fast as the terminal confirms reading it, so over a link with a long
round trip a GIF plays slower than its own rate: at most 64 KB of frames, or
one frame, per round trip. With several GIFs in view they share that, and the
one that has waited longest goes first, so a slow GIF is not held back by a
fast one. When Neovim starts, or a terminal attaches, leaves or resumes, the
first frame or upload waits until the terminal has answered a version query
(XTVERSION), which Ghostty, kitty, WezTerm and tmux 3.2 or newer answer, so
the terminal's answers to Neovim's own queries are not taken for the frames'.
Inside tmux before 3.2, which does not answer it (jupynvim asks the running
tmux for its version once), the query is skipped and the first GIF starts at
once; any other terminal that does not answer it starts the first GIF after
30 s, once per session. If a query's answer only comes later (a very slow
link), the query is used again from then on. Quitting, suspending or
detaching waits for the frames still on their way to the terminal, as long as
the link has been seen to need, up to a bound, so none of the terminal's
answers reaches your shell. Nothing is sent while no terminal shows Neovim
(suspended with CTRL-Z, or after `:detach`); what changed meanwhile is sent
when one does again. On Neovim 0.11 images go to the terminal Neovim was
started in: after `:detach`, `nvim --remote-ui` run in that terminal shows
them again, and one run in another terminal shows none (on Neovim 0.12 new
images and GIF frames go to every terminal UI on the same side of tmux as the
one Neovim started in: tmux wraps the escapes, so a terminal attached from
outside tmux to an editor started inside it, or the other way round, shows
none).

On Neovim 0.11 an image write can land inside one of Neovim's own screen
updates while the terminal is busy, or a screen update inside an image write.
That leaves garbled text on screen (a stray `66:97m`, a broken cell border, or
rows of image data printed as text) until you pause the GIF with
`:JupynvimPauseAnimations` (run it again to resume) and then run `:mode` (or
press `<C-l>` with its default mapping), which clears and redraws the screen;
`:redraw!` does not, and a redraw while the GIF still plays can garble the
screen again. jupynvim holds a replace-mode GIF's frames back while Neovim
redraws the screen (scrolling, typing) and sends the frame its clock is at
once the screen has been still for 150 ms, or after a second at the latest, so
it is rare; a redraw that starts while an image is being written (a GIF frame,
a new plot) can still do it. A swap-mode animation sends no frames, so it
causes none of it, and `:JupynvimPauseAnimations` stops the replace-mode
frames that cause most of the rest. jupynvim keeps image writes few there:
nothing for GIFs out of view, GIF frames only between screen redraws, and a
refresh of the visible images at most once a second, once you stop typing.
Neovim 0.12 writes images in order with the screen and does not have this
problem.

One local backend serves every local notebook, and each remote has one
backend for its notebooks. `:JupynvimReset` reopens every notebook on its own
backend, which restarts its kernel. When a backend is lost, jupynvim restarts it
at once and reattaches its notebooks with their unsaved edits and outputs (their
kernels restart). `:JupynvimRecover` does the same once the automatic restarts
have stopped. It leaves a running backend alone, unless that backend gave no
answer to a restart's kernel start for 330 seconds: then it stops that backend
and starts a new one for every notebook on it. The lines
recovery shows (a restart that failed, a restore the backend refused, a backend
that did not start, the copy saved for a remote notebook) shorten to fit the
message line and each window's top row and keep the command that brings the
backend back; the whole line is in `lua.log` while `log_level` is `info` (the
default) or `warn`. A write of several notebooks (`:wa`) that leaves more than
one of these lines shows one line for all of them: the copies it saved are
counted, with the backends that are down, and any other mix shows its first
line and how many more are in `lua.log`. A notification plugin that replaces
`vim.notify` gets each whole line.

Widgets draw as text until the pixel renderer is in. A slider, a progress bar
or a button shows its state as text, and an Image widget shows its format and
size, not its picture. Nothing in the editor clicks a button or moves a slider
yet, so a widget's callback runs only when the kernel changes the widget.
Images inside an Output widget show above the widget's text, not in place.

Remote LSP is partial. Kernel-driven completion and hover work over SSH, and
a remote notebook gets the language servers you run locally, with its root
found on the remote, but no kernel environment is passed to them (the kernel's
files are on the remote). Its save events name it by its address
(`jupynvim://<alias><path>`), so a hook that makes the folder of a file on save
makes nothing on this machine. Running a full editor language server on the
remote and relaying it is still in progress for notebooks;
editor-side LSP features are most complete on local notebooks.

Past about a thousand distinct 24-bit colors in a session, further colors in
outputs are drawn with the nearest of 512.

A Neovim built without LuaJIT, or one linked against musl as on Alpine,
cannot load the prebuilt `libjupynvim`, and jupynvim runs without it, with
the images PNG only (see Images).

## Thanks

[Magma](https://github.com/dccsillag/magma-nvim) and
[molten-nvim](https://github.com/benlubas/molten-nvim) proved that Jupyter
in Neovim is a real workflow worth investing in. The Jupyter team
documented an excellent
[wire protocol](https://jupyter-client.readthedocs.io/en/stable/messaging.html).
Kitty and Ghostty built the graphics protocol that makes terminal-native
notebooks possible at all.

## License

MIT. See [`LICENSE`](LICENSE).
