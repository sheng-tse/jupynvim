# Tests

Every test lives in a folder named for its kind, then for its area. This page says how to run the suite, where a new file goes, and how it gets wired in.

## Running

```bash
bash tests/run_all.sh            # the whole suite, section by section, with a summary at the end
bash tests/run_concurrent.sh [N] # the whole suite in N copies of the tree at once (default 2)
```

Each run gets its own run dir, kernelspec, tmux server and temp dir, so a suite never touches your shada, undo files, tmux sessions or another suite. `run_concurrent.sh` proves that: the copies start at the same moment, and it exits 0 only when every copy does.

Shell tests set up that env themselves, so you can run one by hand:

```bash
bash tests/screen/cells/undo_screen.sh
```

A Lua spec needs the env around it:

```bash
bash -c 'source tests/lib/suite/test_env.sh; nvim --headless -u NONE -c "luafile tests/spec/cells/cellui_spec.lua" -c "qa!"'
```

## Where a file goes

| folder | holds |
|---|---|
| `audit/` | static checks of the tree: `isolation_audit.py`, `layout_audit.py`, `audit_rules_spec.sh`, `gitignore_spec.sh` |
| `spec/<area>/` | headless specs: `*_spec.lua` in headless Neovim, `*_spec.py`, `*_spec.sh` without tmux, and suite runners that `run_all.sh` runs as sections, such as `web_engines.sh` |
| `screen/<area>/` | real-screen tests through a private tmux server: `*_screen.sh`, `frame_layout.sh` |
| `e2e/` | end-to-end drivers of the real backend and kernel: `*_e2e.lua`, `backend_integration.py`, `widget_protocol.py`, `stream_batches.py`, `kernel_stall.py`, `connfiles_spec.py`, `isolation_spec.py` |
| `lib/<area>/` | helpers tests source, import or run, and the packages `lib/vkitty/` and `lib/mathgrammar/` |
| `fixtures/<topic>/` | data |
| `ci/` | the CI's own scripts |
| `container/<area>/` | tests run inside a Linux container: `*_container.sh`, `*_linux.sh` |

Only `run_all.sh`, `run_concurrent.sh` and this page sit at the top of `tests/`.

A folder that holds folders holds no files: once a kind folder is split by area, every file in it lives in an area folder, even when an area has a single file. A folder with no subfolders holds as many files as it needs.

## Areas

`spec/`, `screen/`, `container/` and `lib/` share one set of area names:

| area | what it covers |
|---|---|
| `backend` | starting the backend, finding a Python environment, RPC calls, kernel connection files, the plugin's log files |
| `cells` | editing cells, moving between them, keymaps, frames, queued cells |
| `ci` | the CI setup |
| `install` | installing the binary and the library, version checks |
| `lsp` | language servers on a notebook |
| `markdown` | Markdown rendering and the math grammar |
| `native` | the in-process library libjupynvim |
| `open` | opening a notebook fast, what runs at startup |
| `outputs` | cell outputs: text, ANSI, images, tables, how much of an output shows |
| `palette` | colors taken from the colorscheme and the terminal |
| `remote` | notebooks on another host: ssh, the explorer, which backend a request goes to |
| `restart` | restarting a backend or a kernel, and what comes back |
| `screen` | helpers of the real-screen tests: the tmux wrapper, `screen_lib.sh` |
| `signing` | release signatures |
| `stream` | what reaches the terminal, in what order and at what pace |
| `suite` | the run env and the suite's own helpers |
| `vkitty` | the headless Kitty graphics harness |
| `web` | the offscreen web engine |
| `widgets` | Jupyter widgets |

Pick the area a test is about, which is usually the first word of its name. If none fits, add an area folder and a row here.

Data goes by topic rather than area, for example `fixtures/styler/` and `fixtures/widgets/`.

## Naming

The end of a test's name says its kind, and the kind says its folder:

| name | folder |
|---|---|
| `<name>_spec.lua` | `spec/<area>/` |
| `<name>_screen.sh` | `screen/<area>/` |
| `<name>_e2e.lua` | `e2e/` |
| `<name>_container.sh`, `<name>_linux.sh` | `container/<area>/` |

`<name>_spec.py` and `<name>_spec.sh` are specs too. A Python test that imports `backend_integration` lives beside it in `e2e/`, since Python finds a sibling module by its folder.

Under `lib/` and `fixtures/` a file may be named for what it serves, so a sourced helper for screen tests can be called `vk_screen.sh`.

## Wiring a new test in

Every test in `audit/`, `e2e/`, `screen/` and `spec/` must be run by `tests/run_all.sh`, or by a test it runs (`e2e/isolation_spec.py` runs under `spec/suite/isolation_spec.sh`): the isolation audit's rule R7 looks for its name on a code line of `run_all.sh`, so a test nobody runs fails the suite. Node helpers elsewhere under `tests/` must be named on a code line of a test.

A headless Lua spec joins the loop of specs as `spec/<area>/<name>_spec`, which gives it a section of its own. Any other test gets two lines in the part of `run_all.sh` it belongs to:

```bash
bash "$ROOT/tests/screen/<area>/<name>_screen.sh"
section "<name> screen" "$?"
```

Either way, say what it covers in the header comment of `run_all.sh`.

A test under `container/` needs a Linux container, so rule R7 does not ask `run_all.sh` to run it, and rule R4 does not ask it to source the per-run env.

Every shell test in those folders runs in the per-run env (rule R4). It sources one of these, which pull in the ones above them:

| source | gives |
|---|---|
| `lib/suite/test_env.sh` | the per-run env |
| `lib/screen/tmux.sh` | a private tmux server, and plain `tmux` lines that go to it |
| `lib/screen/screen_lib.sh` | the helpers of the screen tests that edit a notebook with real keys |

From `tests/spec/<area>/` or `tests/screen/<area>/` that is two folders up:

```bash
source "$(dirname "$0")/../../lib/suite/test_env.sh"
```

## Helpers and data

A helper that tests source, import or run goes to `lib/<area>/`. Data goes to `fixtures/<topic>/`. Neither is wired into `run_all.sh`: the tests that use them are.

## Rust tests

The Rust code keeps its own tests: unit tests in each module's `mod tests`, integration tests in `core/<crate>/tests/`. `cargo test --release` in `core/` runs both, and it is the suite's `cargo test` section.

## The layout audit

`tests/audit/layout_audit.py` runs as the suite's `layout audit` section and fails it on anything out of place. It reads the tree the way git does, so ignored files never count. In a git checkout it lists what git lists (`git ls-files --cached --others --exclude-standard`, kept when the file is on disk), so nothing git ignores counts: the `.gitignore` files, `.git/info/exclude` and your own excludes file, under `run_all.sh` too (`tests/lib/suite/test_env.sh` keeps your `XDG_CONFIG_HOME` for it as `JNV_CALLER_XDG_CONFIG_HOME`). A copy without `.git` is walked by its `.gitignore` files alone and needs no git; the copies `run_concurrent.sh` makes hold only what git lists in your checkout, so they pass where it does. A loose file git does not track (a scratch notebook at the top, say) is named as such: delete it, keep it in the ignored `examples/` playground, or have git ignore it. To run it by hand:

```bash
python3 -I tests/audit/layout_audit.py
```

- L1: a folder that holds folders holds no files, except those on the allowlist.
- L2: a file named `*_screen.sh` belongs under `tests/screen/`, `*_spec.lua` under `tests/spec/` and `*_e2e.lua` under `tests/e2e/`, wherever in the repo it sits. `tests/lib/` and `tests/fixtures/` are exempt.
- L3: every folder of `tests/` is one of the kinds in the table above.
- L4: a Rust module path names each module where it is. `jupynvim_core::kernel::guard`, `jupynvim::runtime::abi` or `crate::kernel::connfile` must match the files under the crate's `src/`, in code, comments, docs and test scripts alike; a path that still names a module where it was before a move fails. A name the module it stands in binds at its top level (a function, a type, an inline `mod`, a `use`, or maybe a glob `use` or a macro) is that item, so `crate::outtext::decode` for a function is fine beside a module `image/decode.rs`.

The allowlist is `ALLOW` at the top of that file, one entry per path with the reason it cannot move: an entry point, a file a tool reads at a fixed path, a module root. `--list` prints it. Before you add an entry, look for the folder the file belongs in; an entry needs a reason as good as the ones already there. A new entry also adds a file it matches to `SELF_TEST_TREE` in the same file, the made-up tree the self-test checks every entry against.

The audit first runs its rules on made-up trees, so it cannot pass by going blind. `--self-test` stops there.
