# Tests

Every test lives in a folder named for its kind, then for its area. This page says how to run the suite, where a new file goes, and how it gets wired in.

## Running

```bash
bash tests/run_all.sh                  # the whole suite, several sections at a time, with a summary at the end
JNV_JOBS=4 bash tests/run_all.sh       # 4 sections at a time
JNV_JOBS=1 bash tests/run_all.sh       # one section after another, each one's output as it comes
bash tests/run_all.sh --list           # the sections after the build, one line each
JNV_SUITE_PART=1/4 bash tests/run_all.sh   # part 1 of the suite in 4 parts (a CI job each)
bash tests/run_all.sh --parts 4        # where each step and section runs when the suite is in 4 parts
bash tests/run_all.sh --section NAME   # one of them, in a run of its own
bash tests/run_concurrent.sh [N]       # the whole suite in N copies of the tree at once (default 2)
```

The suite first runs the static audits, `cargo test` and `cargo build --release` in its own shell. Every section after that, up to the last one (the check for leftover processes), is a run of its own, `bash tests/run_all.sh --section NAME`, and several run at once: `JNV_JOBS` of them, or by default 1 per CPU, at most 16. The CPUs are those the machine has, or fewer when a cgroup CPU quota allows fewer, as in a container. The header line `jobs:` says how many run at a time and why. `JNV_JOBS` must be a whole number of 1 or more; any other value stops the suite with status 2 before its first section.

Each section's output is printed whole, in the order of the table in `run_all.sh`, as soon as it and every section before it are done, so a long section shows nothing until its turn. The summary and the exit status are those of a run of one section after another: the exit status is 0 only when every section passes. With more than one section at a time, a screen test whose cases go through `run_cases` (the undo and boundary screens, for example) is split into blocks of cases, each a run of its own. A section whose timing check other sections running at once can spoil (the stream-measure screen) may run once more alone at the end; its block then shows the line `run_all: NAME is run again alone: <why>`. `JNV_JOBS=1` runs the sections one after another in print order, splits no screen test and runs none again.

CI runs the suite in parts, a job each, side by side (`.github/workflows/ci.yml`): on Linux in four parts of two sections at a time (`JNV_JOBS=2`), on macOS in eight parts of one section at a time (`JNV_JOBS=1`), as its runner spoils the timed checks of a section that runs beside another. `JNV_SUITE_PART=K/N` runs part K of N: every step of the suite's own shell (the audits, `cargo test`, the web engine steps) and every section of the table is in exactly one part, split by their costs so the parts cost about the same and the split is the same on every run and machine; the build and the leftover check are in every part. A part's RESULTS line counts its own steps and sections, and its summary ends with a `PART K/N` line and the part of every step and section of the whole suite, which `tests/ci/check_log.py` reads to check the parts' logs as one run. Unset or empty, it is the whole suite; anything but K/N with 1 <= K <= N <= 99 stops the suite with status 2. `--parts N` prints the split (part or `every`, name, cost); `--list` with `JNV_SUITE_PART` set prints that part's sections. A new step of the suite's own shell is a `jnv_sec_step` line in `run_all.sh` and its code in an `if jnv_sec_on "NAME"` block (`tests/spec/suite/sections_spec.sh` B14 holds both).

On a GitHub runner `tests/ci/run_suite.sh` gives the suite `JNV_SUITE_RERUN=1`: a section that failed beside the others runs once more alone at the end of its part, with nothing else running, and that run decides. Its block keeps the first output above the line `run_all: NAME is run again alone: it failed beside other sections (rc=N)`, and the summary adds `FLAKY: NAME failed beside other sections and passed alone` or `FAIL: NAME failed beside other sections and again alone` after the sections; RESULTS counts the second run's verdict, and `tests/ci/check_log.py` lists the FLAKY lines without counting them as failures. The leftover checks and the run hygiene never run again. Off a runner, or with `JNV_JOBS=1`, nothing runs again for failing (`tests/spec/suite/sections_spec.sh` B15).

`--list` prints one line per section: its group, name, cost, shards and command, tab separated. `--section NAME` runs that section in a run of its own, the way the suite runs it, then the run's leftover check; it exits with the section's status, or with 1 when the section passed and the leftover check did not. It needs the binary the suite builds (`cd core && cargo build --release`), and a section that runs `python` (the backend integration, for one) needs the conda env `jupynvim` active, which the suite activates itself after the build:

```bash
conda activate jupynvim && bash tests/run_all.sh --section 'backend integration'
```

Ctrl-C stops every section run and removes its run dir.

Each run gets its own run dir, kernelspec, tmux server and temp dir, so a suite never touches your shada, undo files, tmux sessions or another suite. `run_concurrent.sh` proves that: the copies start at the same moment, and it exits 0 only when every copy does.

Shell tests set up that env themselves, so you can also run one by hand:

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
| `audit/` | static checks of the tree: `isolation_audit.py`, `layout_audit.py`, `module_names_audit.py`, `image_docs_audit.py`, `shell_portability_audit.py`, `audit_rules_spec.sh`, `gitignore_spec.sh` |
| `spec/<area>/` | headless specs: `*_spec.lua` in headless Neovim, `*_spec.py`, `*_spec.sh` without tmux, and suite runners that `run_all.sh` runs as sections, such as `web_engines.sh` |
| `screen/<area>/` | real-screen tests through a private tmux server: `*_screen.sh`, `frame_layout.sh` |
| `e2e/` | end-to-end drivers of the real backend and kernel: `*_e2e.lua`, `backend_integration.py`, `widget_protocol.py`, `stream_batches.py`, `kernel_stall.py`, `connfiles_spec.py`, `reserved_execute_e2e.py`, `isolation_spec.py` |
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
| `api` | the Lua kernel API (`jupynvim.api`), the scripts recipe built on it, the protocol doc, one run at a time per kernel (`api_queue_spec.lua`, its kernel `fixtures/kernels/queuekernel.py` and `lib/api/queue_drive.py`, which drives that kernel over ZMQ with no backend to check what it counts) |
| `backend` | starting the backend, finding a Python environment, RPC calls, kernel connection files, the plugin's log files |
| `cells` | editing cells, moving between them, keymaps, frames, queued cells |
| `ci` | the CI setup |
| `install` | installing the binary and the library, version checks |
| `jit` | LuaJIT behavior the plugin depends on: the machine-code guard, and the helper that starves a process of machine code |
| `lsp` | language servers on a notebook: what a server is told, what it answers, the kernel's environment, attaching, the root (see below) |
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

### The language-server tests (`lsp`)

Two kinds of test, in `spec/lsp/`, with their helpers in `lib/lsp/` and their data in `fixtures/lsp/`.

- Stand-in servers. Most specs (`bridge_text_spec.lua`, `bridge_notebook_spec.lua`, `kernel_wait_spec.lua`, `translate_spec.lua`, `edit_spec.lua`, `save_spec.lua`, `answers_spec.lua`, `env_spec.lua`, `attach_spec.lua`, `root_spec.lua`, `reopen_lsp_spec.lua`, `resolve_spec.lua`) talk to `lib/lsp/fake_server.py` (one small model of a server, started in its own process with the options a case needs; `--exit-delay` makes it end a while after it is told to exit, as pyright does on a loaded machine, for `env_spec.lua` E12) and to `fake_ls.sh`, `fake_julia.sh` and `fake_r.sh`, which stand in for a server's launcher and for the kernel's Julia and R (and for the R an R server runs, which is asked the same question). `save_spec.lua` runs each case in a Neovim of its own with a real save command (`:w`, `:update`, `:wall`, `:wqa`, `:x`, `:wq`, `:xall`) and checks the events, the files and the fake server's log from outside; conform.nvim is a stand-in in `fixtures/lsp/conform/`, written from its public behavior. `save_plugins_spec.lua` runs the real formatter.nvim, neoformat, ALE and lazy.nvim (the pinned commits in `JUPYNVIM_TEST_LSP_ENV/plugins`, which `lib/lsp/provision.sh` makes with `JNV_PROV_ONLY=plugins`) with black and R's styler on a notebook, in a Neovim of its own for each case, set up as their READMEs say; with the variable unset it prints one `SKIP` line and runs only its two timed checks on stand-ins. `lib/lsp/outputs.lua` makes outputs arrive in a notebook as a kernel's events do (`O.arrive` through the frame clock, `O.arrive_now` at once, `O.settled` waits for the clock, `O.accept` accepts a completion item as `<C-y>` does on every supported Neovim, which a headless Neovim cannot do with the popup menu), for the cases that need rows to change while a save, a request, a completion menu or a formatter waits (the fake can answer late with `--answer-delay` and make every answer name the row of `# MARK` with `--rows`, so a case sees which layout the rows were moved from; `--fmt-black` makes its formatting, rangeFormatting and rangesFormatting answer as black and styler do, normalizing the blank rows between the parts of a text, `--fmt-dropc` makes that formatter lose its comment rows, and `--whole-doc-keep` makes the whole-document edits of a code action, `workspace/applyEdit` and `willSaveWaitUntil` keep every blank row, as a real code action's edit does; `--strict-resolve` makes it refuse, as ruff does, a `codeAction/resolve` or `completionItem/resolve` whose item is not the one it made, which `resolve_spec.lua` uses for a code action picked from its menu and a completion item accepted while output rows move the cells, run as two sections, one per mode). A text-mode server's formatting is asked about a format document that the specs read from the fake's log (`edit_spec.lua` M19 to M23, `save_spec.lua` W25 to W27, `timed_beside_spec.sh` for the budgets B25 and B26); the edits a text-mode server made on the code it holds after the notebook drew rows it never saw (a run's output rows) are written as what they change and land on the rows now (`edit_spec.lua` M21b, M21c and M23, `bridge_text_spec.lua` X1w). `kernel_wait_spec.lua` also starts real python3 kernels, one cell of which prints every 50 ms, to time a hover and a completion beside a running cell, a queued one, the API's run, a remote notebook (a stub alias), no kernel and a kernel that starts (budget B22: the time of the same ask on a `.py` file of the notebook's code view plus 150 ms). They need nothing installed and run in every suite.
- The real servers. `spec/lsp/lsp_servers_spec.sh` runs pyright, basedpyright, pylsp, ruff, ty, LanguageServer.jl and the R languageserver on the notebooks of `fixtures/lsp/notebooks/`: the matrix of `lib/lsp/matrix.lua` (checks C1 to C11 per server, in a Neovim of its own started in a generated foreign checkout), julials once more with the notebook outside the kernel's project, and the guard that `TEXT_MODE` and `NO_CELL_PULL` of `lua/jupynvim/lsp/bridge.lua` are what `lib/lsp/probe_modes.py` finds for the pinned versions. The servers are not part of the repo: `bash tests/lib/lsp/provision.sh DIR` builds them into `DIR` (pinned versions, nothing installed globally, the home directory never written; it needs `uv`, and `julia` and `R` on `PATH` for those two), and `JUPYNVIM_TEST_LSP_ENV=DIR` tells the suite where they are. With the variable unset, or a server missing in `DIR`, that server prints `SKIP <server>: ...` and nothing fails; `edit_spec.lua` runs its real-server cases only then (in a Neovim of its own that it starts first, so that the spec stays under the 300 s a spec may run), and so does `answers_real_spec.lua`, the real-server cases of `answers_spec.lua` (ty, basedpyright, pyright, pylsp, julials and the R languageserver with the package version 0.3.20 and with 0.3.18, which `provision.sh` puts in `DIR/r/lib-0.3.18` as the config `r_language_server_0318`); `DIR/py` also holds python-lsp-black, which makes black pylsp's formatter (`edit_spec.lua` M22 formats notebooks with it, and with the R languageserver's styler and julials, through the format document); they take minutes, so `run_all.sh` runs it once for each group of servers (`JNV_ANSWERS_SERVERS`), and `answers_spec.lua` alone runs the fakes (`JNV_ANSWERS_PART` is `fake`, `real` or `all`).

```bash
bash tests/lib/lsp/provision.sh ~/jnv-lsp-env
JUPYNVIM_TEST_LSP_ENV=~/jnv-lsp-env bash tests/run_all.sh --section lsp_servers_spec
JNV_LSP_SERVERS=ty,ruff JUPYNVIM_TEST_LSP_ENV=~/jnv-lsp-env bash tests/spec/lsp/lsp_servers_spec.sh   # some of the servers, by hand
```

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

A test is one line in the table of sections in `run_all.sh`, in its group and in print order:

```bash
jnv_sec_add 5 "<name> screen" 12 1 bash "$ROOT/tests/screen/<area>/<name>_screen.sh"
jnv_sec_add 4 <name>_spec 3 1 exit_spec spec/<area>/<name>_spec
```

The words of `jnv_sec_add GROUP NAME COST SHARDS CMD...` are:

- `GROUP`: the part of the table it is printed in, the number of the `jnv_sec_group` header line above it.
- `NAME`: the name the summary prints and `--section` takes, unique in the table.
- `COST`: the whole seconds the section takes alone, measured with `bash tests/run_all.sh --section NAME`. It only orders the starts, the longest first, so a rough number costs little.
- `SHARDS`: 1, or more only for a screen test whose cases go through `run_cases` of `lib/screen/screen_lib.sh`, each case starting its own nvim. With more than one section at a time it is then split into that many runs, each taking its block of the cases from `JNV_SHARD`.
- `CMD`: the command and its words, run in the section's own run from the top of the repo, with `$ROOT` set to it: `bash "$ROOT/tests/..."` for a shell test, `python -u tests/...` for a Python one (unbuffered, since a section's output goes to a file), `exit_spec spec/<area>/<name>_spec` for a headless Lua spec that ends with `qa!` when it passes and `cquit 1` when it fails, or `marker_spec spec/<area>/<name>_spec "MARKER"` for one judged by a line it prints. A command that needs more than that goes in a function defined above the table, which the line then names.

Only a static check of the tree, one that needs no binary and runs before the build, goes in the suite's own shell instead: its two lines go in part 0 of `run_all.sh`, below its `case "${1:-}" in` line, beside the audits there:

```bash
python3 -I "$ROOT/tests/audit/<name>.py" "$ROOT"
section "<name>" "$?"
```

Never put a test, a `section` line or a loop of tests above the `case "${1:-}" in` line. Every section's run, and `--list`, reads `run_all.sh` up to that line, so a test there would run in the suite's own shell before the build, and once more in every section's run, many at a time. Above that line the file only sets things up and defines: variables, functions and the table. The sections spec (`spec/suite/sections_spec.sh`, B8) fails when anything else runs there.

Either way, say what the test covers in the header comment of `run_all.sh`.

A restart spec (`spec/restart/`, one that starts real backends and kernels) gets its lines in the table of `run_all.sh` (a `jnv_restart_part` line, named as `jnv_restart_label` names it) instead of an `exit_spec` line, and builds its `case` with `H.part()` of `lib/restart/restart_helpers.lua`, so every case and the run say their time and the load. A spec that needs an editor that has entered (a write during startup interrupts nothing, so `spec/restart/write_chain_spec.lua` cannot show a chain stopping from `-c luafile`) runs itself again under `nvim -l` and passes the output and the verdict on, so the runner and `restart_parts_spec.sh` start it like the others.

A restart spec that runs long gets boundary words in `jnv_restart_bounds` of `lib/restart/restart_parts.sh` (the first word of the case a new part starts at): each part is a line of the table and a section of its own with the whole hang guard, which also checks that it ran as many cases as it lists, and one more line (`jnv_restart_count`) checks that the parts' lists take every case the spec lists once. A new word needs its line in the table. A case too long for a part becomes one case per round; no case moves to another file for its time.

`spec/restart/restart_parts_spec.sh` checks the words and the wiring: the parts of each spec take every case once, in order, a word no case has fails its part, every restart spec says each case's time and its part line, a case of `restart_spec` that raises fails and the next one starts clean (I3's one-round cases too), `run_all.sh`'s table holds exactly one line per part of every restart spec and one count line per spec in parts, and the commands give each part its words, its label and its count.

A test under `container/` needs a Linux container, so rule R7 does not ask `run_all.sh` to run it, and rule R4 does not ask it to source the per-run env. Such a test is a release check, run by hand: `bash tests/container/remote/remote_container.sh` drives the remote save and the exit names of a remote backend against a real sshd in a container (it says `REMOTE CONTAINER: ALL OK`, or what failed, and needs docker and a backend cross-built for the container's architecture). Its headless spec, `spec/remote/remote_container_spec.lua`, cannot run without the container, so `run_all.sh` only checks that the script and the spec parse. `bash tests/container/remote/tmux_versions.sh` runs the paced uploads inside the distribution's own tmux, 3.2a on `ubuntu:22.04` and 3.3a on `debian:bookworm-slim`, in containers with no network (an image built once from `fixtures/remote_tmux/Dockerfile` with the suite's pinned environment, this tree and a library and backend cross-built for Linux): `lib/remote/tmux_route_probe.py` (the terminal's answer to a wrapped request goes to the pane that has the focus) and `screen/remote/upload_pace_screen.sh` cases 2 and 4. It prints `tmux <version>: route ok`, `tmux <version>: pace ok` with the B2 numbers, and last `tmux-versions ok`; `container/remote/remote_lib.sh` holds the builds, the tree copy and the image cache it shares with the other container scripts of that folder. `bash tests/container/remote/remote_matrix.sh` is the remote matrix, the plugin on a real screen in every way a user reaches a server: the screens of the suite that need no container, then Neovim in a container over `ssh -tt` (the questions answered as a terminal over ssh answers them, medium direct, one upload per id, no image byte for a scroll), Neovim here with its backend in the container through a profile whose `transport_cmd` is `lib/remote/ssh_tee.py` around ssh (medium shared memory, the screen against the same notebook run locally, no graphics escape and no image byte twice in the RPC), real mosh in the container (text mode within 1500 ms, half blocks), and the hosts `aws` and `psc` when each connects without a prompt (a skip, with ssh's own line, otherwise); every case prints `RM-xx ok|FAIL|SKIP reason` for the showcase rows it decides, and the last line is `RM-13 ok` only when every row is ok or a skip with its reason (`--list` prints the cases without docker). Its image is `fixtures/remote_matrix/Dockerfile`, its editors' init is `lib/remote/matrix_init.lua`, its checks beyond `lib/vkitty/checks.py` are `lib/remote/matrix_check.py`, and `spec/remote/remote_matrix_spec.py` (a suite section) keeps true what needs no container: the case list, the exit without docker, `ssh_tee.py` and each check of `matrix_check.py` on inputs that must pass and inputs that must fail.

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

## The image tests

The image pipeline is proved at four levels, each its own section of `run_all.sh`:

| where | what |
|---|---|
| `core/native/tests/image_*.rs` and the unit tests of `core/native/src/image/` (`cargo test` section) | the engine: probe, fit, decode, resize, the three media, SVG limits and faces, large rasters, the budgets of `image_perf.rs` |
| `tests/spec/outputs/image_*_spec.lua` | the editor on the real library with a simulated terminal: size, medium, storage, groups, animations, the open's stand-ins |
| `tests/screen/outputs/image_*_screen.sh` | real Neovim in tmux, under the pixel harness (`tests/lib/vkitty/`) for the graphics ones, with the screen read back |
| `tests/spec/outputs/image_measure.sh` | the measured budgets (chunking, tmux wrapping, a 5 MB PNG's UI-thread time and time to the screen, an off-screen GIF, the open of 40 and 160 plots, typing over a slow link, scrolling beside a GIF on 0.11) |

Every timed check's limit is a number for the 16 core M3 Max it was set on, held at the run's machine factor: `run_all.sh` measures it once before its first step (`lib/suite/machine_factor.lua`: the slowest of five kinds of work against that Mac, or how late 5 ms sleeps wake, at least 1 and at most 8; 1.00 on that Mac at rest), prints it in its header (`machine:`) and exports it as `JNV_MACHINE_FACTOR` to every section. An absolute limit is the limit times the factor, a ratio limit 1 + m is 1 + m times the factor (at most 1.5); `lib/cells/perfclock.lua`, `lib/vkitty/perfclock.py`, the `budgeted` helpers of the specs, the shell's `jnv_mf_scale` (`lib/suite/machine_factor.sh`) and the Rust budgets (`lib/suite/machine_factor.rs`) all read it. A run by hand measures it at the first helper that asks and keeps it in the run dir; `JNV_MACHINE_FACTOR=1` holds every limit as written. On a GitHub runner (`GITHUB_ACTIONS=true`) a measurement, a performance figure against its budget and never a functional check, that is over its factored limit but within 3 times it prints a `REPORT` line naming the check, the figure and the limit and passes; beyond 3 times it fails, and anywhere else over the limit fails as always (the runner rule: `report` in `machine_factor.lua` and `.py`, `jnv_mf_report` in `.sh`, `report` in `.rs`; for a ratio 1 + m the 3 times is of m). `spec_out` shows a spec's `REPORT` lines in the suite's log, `tests/ci/check_log.py` lists them after its problems and counts none, and `spec/suite/runner_rule_spec.sh` holds the rule in each language. A CI job that runs no suite measures the factor with `tests/ci/measure_factor.sh`. `image_measure.sh` decides each figure by `tests/lib/vkitty/perfclock.py` (a run the host disturbed is undecided and runs again, a limit is never relaxed). Its `open_time` case also decides on what the CPU was doing: `image_measure.py open-rule-check` runs the rule on made-up sessions first, and each real session prints a line with the efficiency-core time and the performance-core clock of its windows, so a figure is judged only on the sessions the CPU's state left clean. A check whose verdict is a duration never decides beside other sections: `tests/lib/outputs/timed_beside.lua` writes it to `JNV_SECTION_QUIET` and the runner runs the section again alone; `image_measure.sh` asks at once. `tests/spec/suite/image_beside_spec.sh` proves that, with `JNV_IMAGE_FORCE_OVER=1` (which only it sets) making every timed check read as over its limit.

## Helpers and data

A helper that tests source, import or run goes to `lib/<area>/`. Data goes to `fixtures/<topic>/`. Neither is wired into `run_all.sh`: the tests that use them are.

The pinned LazyVim config (`fixtures/lazyvim/`) is installed once by `lib/open/lazyvim.sh` and then used read-only and offline. A test sources the script and calls `jnv_lazyvim_home`, which installs it into `${JNV_LAZYVIM_DIR:-tests/.tmp/lazyvim}/<hash of the fixture>` on the first call (the network is used then) and sets `JNV_LAZYVIM_HOME`; a later call takes the home at once only when it is whole where it is (its `.complete` names the path it was made at, every plugin has its `.git`, every mason tool resolves, blink.cmp has its library), so a home copied or moved from another place, or missing a part, is installed again; a test points `XDG_CONFIG_HOME` at its `config` and `XDG_DATA_HOME` at its `data`. `bash tests/lib/open/lazyvim.sh check` installs it if needed and starts a real Neovim on it. `tests/.tmp/` is git-ignored scratch: delete it to reclaim the space.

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

## The module names audit

`tests/audit/module_names_audit.py` runs as the suite's `module names audit` section, right after the layout audit. `lua/jupynvim/init.lua` builds the module table and hands it to the modules it installs (`require("jupynvim.backend.connect").install(M)` and the like), which write their functions onto it; two files that define the same name do not clash anywhere a file is read, and whichever installs last silently replaces the other. The audit reads init.lua's `install(M)` lines, so a module added later is checked without a change to it, and fails naming every name that two of those files define (`function M.n(`, `M.n = function`, `M.n = <a function of the file>`, or `M.n = ...` at the start of a line), with each file and line. It is static and takes a few milliseconds, and it first runs its rules on made-up trees; `--self-test` stops there.

```bash
python3 -I tests/audit/module_names_audit.py
```

## The image docs audit

`tests/audit/image_docs_audit.py` runs as the suite's `image docs audit` section. It ties what the README and the pages of `docs/` say about images to the code they describe, so a change on either side fails it: D1 nothing names the tools the image pipeline replaced (an image converter, a character-art program) but the old name of the text renderer (one line of the docs and the lines of the Lua that map it) and the tests that prove no such process starts; D2 each image option of the block in `docs/configuration.md` shows the default `init.lua` gives it, and so does any the README's short block shows, and the `:JupynvimImageMode` row lists the modes the command takes; D3 every `:Jupynvim` command the docs name is created by the plugin; D4 each claim (a type, a number, a medium, a font, a limit) is stated in the docs and true of a line of the code; D5 the sentences the old pipeline made true are gone; D6 the docs have no em or en dash; D7 the backend's `kitty_*` methods and the Lua frontend's calls of them are the same set; D8 a string the README quotes exactly is the one the code makes, computed from the code: the line shown in place of an image without libjupynvim for the type each quote names, the names of the shared-memory objects and files with their numbers in hex, every `stdpath()` path (or a folder of one), written `stdpath("k")/a/b` or as Lua, built by the plugin's Lua in one expression or in steps (a folder kept in a local or a field, or returned by a function of the same or another module, and joined later; `vim.fs.joinpath`; `string.format`), and every `JUPYNVIM_` variable, read by a file of code (any crate, script or Lua file; a comment or a doc does not count). Like the layout audit it reads the root `.gitignore`'s folders as not part of the tree, and it runs its rules on made-up trees first (`--self-test` stops there):

```bash
python3 -I tests/audit/image_docs_audit.py
```

## The shell portability audit

`tests/audit/shell_portability_audit.py` runs as the suite's `shell portability audit` section. The suite also runs where `/bin/bash` is bash 3.2 (macOS, and the GitHub runner, which starts every section with it) and where `/bin/sh` is dash (Debian, Ubuntu), and a script a newer bash reads fine can stop there before its first case. S1: every shell script git lists (`*.sh`, `*.bash`, or a file with a `sh` or `bash` `#!` line) parses (`-n`) with `/bin/bash` when that is a bash before 4, and a script whose `#!` line names `sh` also parses with dash; a shell the machine lacks is skipped with a note. bash 3.2 reads the quotes of a here-document inside `$(...)`, so one apostrophe in such a body leaves the whole script unparsed: send the program's output to a file instead. S2: under `set -u` a bash before 4.4 calls an empty array unbound, so `"${a[@]}"` and `"${a[*]}"` stop the script. No script has a plain `${a[@]}` or `${a[*]}` anywhere but in a whole-line comment: write `${a[@]+"${a[@]}"}` (a `"${a[*]}"` of its own becomes `"${a[*]+"${a[*]}"}"`), which is the same expansion for an array with elements and gives what bash 4.4 gives for an empty one. Counts (`${#a[@]}`), elements (`${a[i]}`) and the other forms (`${a[@]:1}`, `${!a[@]}`) are fine. The rule has no exceptions and reads no flow, so it never has to guess whether an array can be empty. It runs its rules on a made-up tree first (`--self-test` stops there):

```bash
python3 -I tests/audit/shell_portability_audit.py
```
