# Changelog

Every release and its full notes are on the [releases page](https://github.com/sheng-tse/jupynvim/releases). This file starts at v0.5.0.

## v0.5.0-beta.2 (pre-release)

The second beta of v0.5.0. What changed since v0.5.0-beta.1:

- When the backend dies, from a crash, a kill or a dropped ssh session, a new one starts at once and every open notebook comes back from the editor's own copy with its unsaved edits and outputs, its kernel restarted on the same kernelspec. `:w` always saves, and three exits within a minute wait for `:JupynvimRecover` (#43).
- Outputs show the colors and styles the kernel sends instead of raw escape codes, and the cell footer names the kernel's real language (#42).
- The first cell's top border stays in view on open, after adding a cell and after every way back to the top. Cells get a blank row before their bottom border and before their first output, and the right border never covers text (#51).
- A notebook is on screen within about 0.1 s of opening it and its kernel is ready about 0.3 s later. Runs asked for while the kernel starts are queued, and a kernelspec whose interpreter is gone says which path is missing.
- Images are decoded and drawn in Rust inside Neovim, with no converter program, at their natural size up to the window. `image_rows` and `image_cols` are now caps and unset by default, and `image_scale`, `image_memory_mb` and `fetch_fonts` are new. Animations upload each frame once, images load as their cell comes near, and terminals without Kitty graphics get images as half blocks.
- Neovim on a server works over ssh, in tmux and under mosh with no setting, and a backend on a server draws from shared memory when Neovim runs on your machine.
- Streaming output is batched and drawn at most about 30 times a second, and large outputs no longer stall the editor.
- Language servers see a notebook as one program in document order, with LanguageServer.jl and the R languageserver getting the kernel's environment. Server edits touch only code rows, and `:w` runs the save events, so format on save works.
- A kernel API, `require("jupynvim.api")`, runs code on a kernel from any buffer, with a recipe for scripts in `docs/scripts.md` and the backend protocol in `docs/PROTOCOL.md` (#40).
- An offscreen web engine, `jupynvim-web`, installs with the backend and draws SVGs that hold HTML. `:JupynvimWeb` shows its state.
- Release assets are signed and verified before use, by the installer and by the remote deploy. Linux arm64 gets a prebuilt backend. Connect and deploy warnings stay on screen until a key, and the logs are capped at 5 MiB.
- In command mode `<C-r>` redoes the cell operation `u` took back (#49, by @WillemvanLoenen). While editing, the keys cell mode takes run your own global mappings of them.
- CI runs the whole test suite on Linux and macOS, the suite runs its sections in parallel, and the tests live in folders by kind and area.

## v0.5.0-beta.1 (pre-release)

The first beta of v0.5.0. What changed since v0.4.6:

- On Neovim 0.12 images are written in order with the screen, so they no longer garble text or break cell borders. A GIF out of view sends nothing, GIFs keep their own speed and wait for a slow terminal, and nothing is written while Neovim is suspended or detached. New commands: `:JupynvimPauseAnimations` and `:JupynvimRenderStats`.
- Images wider or taller than 116 cells draw every row and column.
- Every notebook talks to its own backend. A local notebook runs, saves and completes on the local backend while a remote session is active, `:JupynvimUseLocal` no longer stops a backend, and a remote file is one buffer by whichever name you open it.
- Widgets from ipywidgets 8 talk to the kernel: `tqdm.notebook` bars update live, Output widgets capture what is printed inside them, and the widget state is saved in the notebook. They draw as text for now.
- Colors come from your colorscheme, as 35 tokens you can override with `palette = { ... }` and list with `:JupynvimPalette`.
- The in-process library `libjupynvim` installs with the backend and runs heavy work off the UI thread. Everything works without it.
- Kernel connection files are kept in a private per-user runtime directory and removed when kernels stop or jupynvim exits, and kernels start faster.
- A second notebook opened while the first is attaching joins its backend instead of starting another (#44, by @nyxar77).
- A pandas Styler shows its table as aligned text instead of its repr (#45, by @Matthew-Eucaristo).
- The comment above `image_rows` names the real default, 16x48 (#46, by @Matthew-Eucaristo).
- A project's Pixi environment is found automatically when ipykernel is installed in it (#47, by @jdefowler).
- Run all, run above and run below mark the cells waiting behind the running one as queued (#48, by @ClaytonMcCray).
- `:checkhealth jupynvim` starts with the plugin's version. `JUPYNVIM_LOG_DIR` moves `core.log`, and `JUPYNVIM_RELEASE_BASE` points downloads at a mirror.
- The release workflow refuses a tag that is not the version in `core/Cargo.toml`.
