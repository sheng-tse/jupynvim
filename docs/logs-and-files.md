# Logs and other files

This page says which files jupynvim writes outside your notebooks, where they are, and how to read the logs when you report a bug.

The **backend** is `jupynvim-core`, the helper program that reads notebooks and talks to your kernels. The **frontend** is the Lua part that runs in Neovim. A **kernel** is the program that runs your code.

## Logs

| Log | What is in it | Where |
|---|---|---|
| `lua.log` | What the Lua part did. Messages that end in `see the log` mean this one | `jupynvim/` in the folder that `:echo stdpath("cache")` prints |
| `core.log` | What the backend did | `~/Library/Caches/jupynvim/` on macOS, `$XDG_CACHE_HOME/jupynvim/` elsewhere |
| `web.log` | What the browser for web pages did | Next to `lua.log` |

For more detail, start Neovim with `JUPYNVIM_LOG=debug nvim`, or set `log_level = "debug"`.

Backend logs to `~/Library/Caches/jupynvim/core.log` on macOS and `$XDG_CACHE_HOME/jupynvim/core.log` elsewhere. Set `JUPYNVIM_LOG_DIR` to write `core.log` to another directory. Set `JUPYNVIM_LOG=debug` for verbose output. The Lua frontend logs to `vim.fn.stdpath("cache") .. "/jupynvim/lua.log"`, and that is the log a notice ending in `see the log` means: it has the whole reason, and the whole story around it, which `:messages` (where a shortened notice's whole line is) does not. When the backend exits unexpectedly, the exit line in `lua.log` names the signal that ended it, and a panic is written to `core.log`. The web engine's helper logs to `web.log` beside `lua.log` (`JUPYNVIM_WEB_LOG=debug` for more).

`core.log` and `lua.log` are capped at 5 MiB. When a write would take a log past the cap, its newest lines (up to 5 MiB) move to `core.log.1` or `lua.log.1` and the log starts over, so a log and its `.1` file take about 10 MiB at most together. A single line holds at most 65536 bytes; a longer one is cut and ends with `[cut <n> bytes]`. New log files are readable and writable by you only (mode 0600). A log path that is not a regular file (a named pipe, a directory, a device) is left alone, and nothing is logged there.

## Kernel files

jupynvim and a kernel find each other through a small file, the **connection file**. It holds the kernel's addresses and the secret that protects them, so it is kept where only you can read it.

Each kernel's connection file is written to a runtime directory only you can access: `jupynvim` inside `$XDG_RUNTIME_DIR` when that is a private directory of yours (no group or other access), otherwise `jupynvim` inside Jupyter's runtime directory (`$JUPYTER_RUNTIME_DIR`, else `runtime` in Jupyter's data directory: `$JUPYTER_DATA_DIR`, else `~/Library/Jupyter` on macOS and `$XDG_DATA_HOME/jupyter` or `~/.local/share/jupyter` elsewhere), otherwise `jupynvim-<your uid>` in the system temp directory (`$TMPDIR` when set).

Set `JUPYNVIM_RUNTIME_DIR` to an absolute path to use `jupynvim` inside that directory instead; the directory itself is left as it is (when it does not exist, it is made with mode 0700, as is every missing directory above it). In a directory with the sticky bit that others can write to, such as `/tmp`, the name is `jupynvim-<your uid>`.

A directory is used only when it and every directory above it can be written to only by you or root: one your group can write to is skipped, even when you are its only member, while one with the sticky bit is fine. On macOS access control lists count too: a directory with an entry that lets anyone but root add or delete entries in it is skipped, an entry naming you included (it adds nothing to the mode; on Linux a POSIX ACL entry that lets someone write shows in the mode; NFSv4 ACLs are not read). A directory that cannot be used is skipped for the next one, and `core.log` says why.

Directories are created with mode 0700 and files with mode 0600, and a runtime directory of yours (`jupynvim` or `jupynvim-<your uid>`) that already exists with group or other access is set to 0700, also one inside `JUPYNVIM_RUNTIME_DIR`. On macOS the runtime directory keeps no access control list entry but root's, so nothing in it inherits one.

### When kernel files are removed

A kernel's file is removed when the kernel stops, and the backend's directory when the backend exits. A backend that starts a kernel also runs one small helper process, `jupynvim-core --guard`, which stops that backend's kernels and removes its directory when the backend ends without doing so itself (for example when it is killed). When the backend and the helper are both killed, the files they leave are removed the next time jupynvim starts, but not the kernels: ipykernel exits by itself about a second after its backend is gone, while other kernels (IJulia, IRkernel, a kernel started by a wrapper script) keep running until you stop them. In a runtime directory shared by several machines, such as a cluster home directory, a directory another machine left is removed once nothing in it has changed for a week; on a file system without working file locks it stays until you remove it. A remote backend does the same on its host.

## Kernels that fail to start

ipykernel picks its own ports and writes them to the connection file; other kernels get ports reserved for them. jupynvim tells ipykernel apart by its command line. A kernel taken for ipykernel that never writes its ports back fails to start after 5 minutes: add `"jupynvim": {"ports": "reserved"}` to the `metadata` of its `kernel.json` (`"kernel"` does the opposite).

Any kernel that is not ready 5 minutes after it was started fails to start, and its processes are stopped. If a kernel's first start takes longer, as a first IJulia start that precompiles its packages can, run that step once outside jupynvim (for IJulia, `julia -e 'using IJulia'`). A kernel's own process must keep running while the kernel runs: a launcher that starts the kernel in the background and exits (a daemonizing wrapper script, `docker run -d`) makes the start fail with `kernel '<name>' exited during start`; run such a launcher in the foreground instead (`exec` in a wrapper script, `docker run` without `-d`).
