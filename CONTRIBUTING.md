# Contributing to jupynvim

Thanks for helping. Bug reports, ideas and pull requests are all welcome.

- **A bug or an idea:** open an [issue](https://github.com/sheng-tse/jupynvim/issues/new/choose). For anything bigger than a small fix, open the issue before the pull request, so we can agree on the approach before you spend time on it.
- **A question:** ask in [Discussions](https://github.com/sheng-tse/jupynvim/discussions).
- **A security problem:** never in a public issue. See [SECURITY.md](SECURITY.md).

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md).

## Set up

You need Neovim 0.11 or newer, git, and the current stable [Rust](https://rustup.rs), on macOS or Linux.

```sh
git clone https://github.com/sheng-tse/jupynvim
cd jupynvim/core
cargo build --release
```

Then tell your plugin manager to use your copy. With lazy.nvim:

```lua
{ dir = "~/path/to/jupynvim", opts = {} }
```

After a change to the Lua code, restart Neovim. After a change to the Rust code, run `cargo build --release` again first.

## Where things are

| Folder | What is in it |
|---|---|
| `lua/jupynvim/` | The plugin: cells, keys, images on screen, language servers, remote computers |
| `core/src/` | The backend, a program that reads notebooks and talks to kernels |
| `core/native/` | The library that Neovim loads to draw images and work out colors |
| `core/web/` | The helper that draws web pages in outputs |
| `docs/` | The guides |
| `tests/` | The tests, sorted by kind and topic. [tests/README.md](tests/README.md) explains where each one goes |

[How jupynvim works](docs/architecture.md) describes how the parts fit together.

## Run the tests

The tests start real kernels in a [conda](https://conda-forge.org/download/) environment named `jupynvim`. Make it once:

```sh
conda env create -f tests/ci/environment.yml
```

Then run everything, which takes a while:

```sh
bash tests/run_all.sh
```

While you work, run only the part you need. `--list` shows the names:

```sh
bash tests/run_all.sh --list
bash tests/run_all.sh --section 'cell-ops spec'
```

The tests use folders and a tmux server of their own, so they don't touch your setup. GitHub runs all of them on Linux and macOS for every pull request. If it's your first one here, they start after a maintainer approves the run.

## Make a change

- Fix the cause, not only what you can see of it.
- Add a test for what you changed, and check that it fails without your change.
- Match the code around yours. Comments say why, not what.
- Put a new file in the folder for its topic. A test checks this.
- Keep the README short. Details go in the guide for their topic under `docs/`, in plain words, and a word that isn't from Vim is explained where it first appears. If you move or reword a sentence that a test checks, the test tells you.

## Open a pull request

- Keep it to one change. Small ones get reviewed sooner.
- Start the title with what kind of change it is, in lowercase and without a period at the end: `feat:`, `fix:`, `perf:`, `docs:`, `refactor:`, `test:` or `chore:`. For example, `fix: keep the cursor in its cell after undo`. Pull requests are merged as one commit, and the title becomes its message.
- For a change on screen, add a screenshot from before and after.
- By contributing, you agree that your work is licensed under [MIT](LICENSE), the project's license.
