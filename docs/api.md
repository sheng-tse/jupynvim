# jupynvim.api

Kernels of their own, from any buffer: a `.py`, `.jl` or `.R` file, a scratch buffer, a plugin of yours. You start a kernel, run code on it, and get the outputs as they arrive, with completion, inspection, interrupt, restart and the kernel's state. The same calls reach the kernel an open notebook owns, local or on a remote, so a script and the notebook's cells share one namespace. The API runs code. It never edits a notebook, a buffer or a file.

API version: 1.0.0

The API follows semantic versioning. A minor version only adds (a function, an option, a field, an event); a major version may remove or change what a script relies on. `require("jupynvim.api").version()` returns the version as a `vim.Version`, so `vim.version.ge(api.version(), "1.0.0")` tells a script whether the API has what it uses.

```lua
local api = require("jupynvim.api")

api.kernel.start({ language = "python" }, function(err, kernel)
  if err then return vim.notify(err, vim.log.levels.ERROR) end
  kernel:execute("1 + 1", {
    on_output = function(output) print(api.output_text(output)) end,   -- 2
    on_done = function(err, result) print(err or result.status) end,   -- ok
  })
end)
```

Every callback runs from the main loop, never inside the call that registered it, so it is safe to call back into the API from one. A callback that raises is reported once (`jupynvim.api: a callback failed:` and the traceback, at the error level) and the rest goes on: the other callbacks and the next outputs are not lost.

## Starting a kernel

`start` and `find` take one table of options. None of them is required when the buffer is a file whose filetype names a language.

| option | meaning |
|---|---|
| `kernelspec` | the name of a kernelspec (`python3`, `julia-1.10`, `ir`). A kernel whose name is it, or starts with it and `-`, matches |
| `language` | the language of the kernel (`python`, `julia`, `r`), compared without regard to case. With no `kernelspec`, the usual kernelspec of the language starts, and any kernelspec of that language is found |
| `new` | `true` always starts a kernel of its own, never reuses one and never shares a start |
| `backend` | where the kernel runs: `local`, or the name of a profile of `remote` in `setup()`. The default is the backend of a `jupynvim://<alias>/...` buffer, else `local` |
| `cwd` | the directory the kernel starts in. The default is the directory of the buffer's file (here, when it exists), else the working directory; for a remote buffer the directory of its path, else the remote home |
| `buf` | the buffer the defaults come from (0 or none: the current one) |
| `notebook` | the kernel of an open notebook instead of one of its own: its buffer, `0` for the current buffer, its absolute path, or `jupynvim://<alias>/<path>` for a notebook of a remote. The notebook owns its kernel, so `kernelspec`, `language`, `new`, `backend` and `cwd` are not read (see A notebook's kernel) |

With no `kernelspec`, no `language` and no `notebook`, the language is the buffer's filetype. A buffer with no filetype gives the error `say which kernel: notebook, kernelspec or language`.

The `auto_venv` option of `setup()` (on by default) goes to the backend with every start and restart, which then treats the kernel as it does a notebook's: a Python kernel started with no `kernelspec` takes the project's `.venv`, `venv`, `env` or Pixi environment, looking from the kernel's directory upward.

### Reuse order

`start` and `find` with a `kernelspec` or a `language` reuse a kernel that already runs on the same backend, so a script does not start a kernel per call. The kernels of open notebooks come first: the notebooks shown in the current tab, in window order, then the other notebooks, the one used last first (the use time Neovim keeps for a buffer, to the second; a tie goes to the newer buffer). Each is asked what its kernel is, in turn, and one that does not run, or is not what was asked for, is passed over. Then the kernels of the API's own: the one used last wins, and starting it, finding it and running code on it all count as a use. A kernel that is dead is never reused; one that is restarting is (its runs wait for the new kernel). `new = true` starts one regardless.

A `kernelspec` matches a kernel whose name is it, or starts with it and a dash (`julia` matches `julia-1.10`, `jul` does not). A `language` matches without regard to case.

Starts of the same kind (the same backend, `kernelspec` and `language`) share one kernel while it is on its way: a `start` or `find` made before that kernel is up (two calls in the same moment, or a second one while the kernel launches) waits for it and gets the same handle once it is up, and a start that fails gives its error to every caller. A start with `new = true` is its caller's own and is not shared. No handle is given out before its kernel is up.

### A notebook's kernel

`start({ notebook = buf })` gives the handle of the kernel an open notebook has, `find({ notebook = buf })` the same when it runs, and a `start` or `find` by `kernelspec` or `language` gives it when the reuse order above finds it. There is one handle per notebook, whichever way it was reached. Its `notebook` field is the notebook's buffer and its `backend` the notebook's own (`local`, or the alias of its remote).

```lua
api.kernel.start({ notebook = 0 }, function(err, kernel)    -- the notebook in this window
  kernel:execute("print(x + 1)", { on_output = function(out) print(api.output_text(out)) end })
end)
```

What a script runs goes to the kernel the notebook's cells run on, in the same namespace: a variable one sets the other sees. The script's runs are not the notebook's: no cell shows their output, runs or counts, and the notebook is not modified, so nothing of it needs saving. A notebook's own cell runs show in the handle as state: it is `busy` while a cell runs.

The notebook owns its kernel, so the notebook starts, restarts and stops it:

- `start` on a notebook with no kernel starts the one the notebook would start by itself (what its `<leader>ns` does), and joins a start already on its way (the open's own, the key, another call) instead of starting a second kernel. `find` gives `nil` for a notebook with no kernel, and waits for a start that is on its way.
- `kernel:restart(cb)` and `kernel:interrupt(cb)` are the notebook's own restart and interrupt: its cells that were running are released as they are when the user restarts.
- `kernel:shutdown(cb)` is refused: `cb` gets `a notebook owns its kernel; stop it from the notebook`, and nothing else happens.

Whatever changes the notebook's kernel, the handle tells once and in order, the runs it ended before the event: the user's restart, the restart key, the picker's switch of kernel and a restart by the API give a `restart` event (the runs the old kernel had end with `the kernel restarted`); the stop key gives `exit` with `stopped`, the kernel's death `died`, and a start or a restart (the start key, the user's restart, the restart key or the API's `restart`) brings it back with a `restart` event, so a handle outlives its kernel. When that event comes the handle is up again: it runs code, and a `start` of the notebook or of its language gives it without starting another kernel. A notebook read again with `:e!` gets a new session and a new kernel: the runs end with `the kernel restarted`, the handle is `starting`, and `restart` comes when the new kernel is up, or `exit` with `failed` when it cannot start. When the notebook's buffer is wiped, the runs end with `the notebook was closed`, then `exit` with `closed` is told, and the handle is gone from `list()` for good. When the notebook's backend exits, the runs end with `the backend exited` and `exit` with `backend` is told. jupynvim starts a new backend at once and puts the notebook back on it with its kernel restarted, and the handle comes back with a `restart` event when that kernel is up, as after a restart. When jupynvim stops restarting the backend (three crashes within a minute, a backend that cannot start, `:JupynvimDisconnect`), the handle stays, dead, until the notebook is put back (`:JupynvimRecover`), which brings it back the same way.

Errors are the ones of a kernel of the API's own, with these: `no open notebook: <x>` (a buffer that is no notebook, or a path no open notebook has), `the notebook was closed`, `the backend exited` (a call on a notebook whose backend is gone starts no backend).

### Remote buffers

A buffer named `jupynvim://<alias>/<path>` belongs to the remote `<alias>`: a kernel started from it runs there, in the directory of the path, with the files of that machine. `backend = "<alias>"` does the same from any buffer, in the remote home unless `cwd` says another directory. A remote that has no kernel API (a `jupynvim-core` older than this release) answers `the backend <alias> has no kernel API (protocol <n>); update jupynvim-core there`. Nothing is sent to it but that one question.

## Functions

### `api.version()`

Returns the API's version as a `vim.Version`; `tostring()` of it is the `API version:` line above.

### `api.output_text(output, opts)`

The text of one output, for a script that only wants to print or collect what a run says:

- a stream: its text;
- an error: its traceback, one line per entry (`ename: evalue` when it has none);
- a result or display: its `text/plain` (a list is joined), or `[<first mime type>]` when it has none, the mime types sorted;

with every escape sequence removed (the colors and cursor moves of CSI, the titles and links of OSC) and each line cut to what follows its last carriage return, so a progress bar that rewrites itself gives its last state. `output_text` of anything that is not an output is the empty string.

`opts` is optional. `{ keep_cr = true }` leaves every carriage return where it came (the escape sequences still go), for a script that joins the streams of a run into one text, as a terminal shows them, and resolves the returns over the joined text: a progress bar often rewrites its line across outputs, each one starting with a carriage return or ending with one, so cut one output at a time it shows every state on a line of its own. The recipe in [scripts.md](scripts.md) shows its outputs this way.

### `api.kernel.start(opts, cb)`

Starts a kernel, or gives the one that fits (see the reuse order). `cb(err, kernel)` runs once. `err` is a string and `kernel` nil when the start fails: there is no such kernelspec (`no kernelspec found for '<name>'`), the backend is unknown (`no remote profile '<alias>'`), the backend has no kernel API, the directory does not exist, or the options are not what `start` takes. A start that fails leaves nothing behind.

```lua
api.kernel.start({ kernelspec = "python3", cwd = "~/project" }, function(err, kernel) ... end)
```

### `api.kernel.find(opts, cb)`

The same options as `start`, and the kernel `start` would reuse, without starting one: `cb(nil, kernel)`, or `cb(nil, nil)` when none runs. While a start of that kind is on its way, `find` waits for it and gives its answer: the kernel once it is up, or the error of a start that failed. `new` has no meaning here.

### `api.kernel.list()`

The kernels of the API this editor holds, the oldest first, as a list of handles. A kernel is in it once its start has been answered. A kernel that died stays in it, because `restart` revives it; a kernel that was shut down, or whose backend exited, does not. The handle of a notebook is in it while the notebook's buffer lives, dead or not, and goes when the buffer is wiped.

### `kernel:execute(code, opts)`

Runs `code`. Returns the run's id, a string, or nil when the run cannot start (`on_done` still tells why). All of `opts` is optional:

| field | called with |
|---|---|
| `on_output(output)` | each output as it arrives: a stream, an execute result, a display or an error, in the shapes of Outputs below |
| `on_clear(wait)` | `clear_output`: `wait` is true when the next output replaces what was shown |
| `on_update(display_id, output)` | an update of a display that an earlier output created with that id |
| `on_done(err, result)` | the end of the run, once. `result` is `{status, execution_count}`: `status` is `ok`, `error` (the code raised; the error came as an output) or `aborted`; `execution_count` is nil when the kernel gave none |
| `store_history` | `false` keeps the run out of the kernel's history and does not count it (default `true`) |
| `silent` | `true` runs as quietly as the kernel allows: no result, no history (what the code prints still arrives) (default `false`) |

A run ends exactly once, through `on_done`, whichever way it ends. `err` is nil when the kernel ran the code, even to an error in it, and a string when the run did not complete: `the kernel is not running`, `the kernel restarted`, `the kernel exited`, `the kernel was stopped`, `the kernel was shut down`, `the backend exited`, the backend's own message for a request it refused, or the reason a restart failed. Runs on one kernel go to it, and run, in the order they were issued, however many are issued at once. The backend hands them to the kernel one at a time, each once the run before it is over. A run issued while the kernel restarts waits for the new kernel.

The kernel gets no answer to `input()`: it raises there, as it does in a notebook.

```lua
kernel:execute("import time\nfor i in range(3):\n    print(i, flush=True)\n    time.sleep(1)", {
  on_output = function(out) vim.print(api.output_text(out)) end,
  on_done = function(err, res) vim.print(err or res) end,
})
```

### `kernel:complete(code, cursor_pos, cb)`

Asks the kernel for completions. `cursor_pos` counts code points (a character with a combining mark counts two, an emoji one), default the end of `code`. `cb(err, reply)` gets the kernel's reply: `matches`, `cursor_start`, `cursor_end`, `metadata`, `status`. `err` is `the kernel is not running` or `the kernel is restarting` when the kernel cannot be asked, and the backend's message when the request fails. A kernel answers these between runs, so while it is busy with a run that lasts longer than two seconds the callback gets `complete_request timed out`.

### `kernel:inspect(code, cursor_pos, opts, cb)`

Asks the kernel about the object at the cursor: `cb(err, reply)` with `found`, `data` (mime types: `text/plain` holds the documentation), `metadata` and `status`. `opts.detail_level` is 0 (brief, the default) or 1 (full). `opts` may be left out: `inspect(code, cursor_pos, cb)`. Errors as `complete` (`inspect_request timed out` for a busy kernel).

### `kernel:interrupt(cb)`

Interrupts the run the kernel is busy with: for a Python kernel the run ends with status `error` and a `KeyboardInterrupt` output. `cb(err)` tells whether the request went through (`err` nil), not that the run has stopped; `on_done` tells that. On an idle kernel it does nothing.

### `kernel:restart(cb)`

Replaces the kernel with a new process of the same kind (the same `kernelspec`, `language`, `auto_venv` and directory): its variables are gone. The runs the old kernel had end with `the kernel restarted`; runs issued while it starts wait for the new one. `status()` is `starting` from the call until the new kernel is up. A dead kernel (it exited, or was stopped) is revived. `cb(err)` runs when the new kernel is up, or, when no kernel could be started (its kernelspec was uninstalled meanwhile), with the reason: every run then ends with it and the handle is `dead` (`exit` with `failed`). Calling `restart` while one runs joins it. A handle that was shut down, or whose backend exited, cannot restart: `cb` gets the reason.

### `kernel:shutdown(cb)`

Stops the kernel and closes its session in the backend. The runs it had end with `the kernel was shut down`, the handle leaves `list()` and is `dead` for good (`exit` with `shutdown`). `cb(err)` runs when the backend has closed it. Calling it again does nothing. A notebook's kernel is not the API's to shut down: for it `cb` gets `a notebook owns its kernel; stop it from the notebook` and the kernel goes on.

### `kernel:status()`

`starting` (a restart is on its way; for a notebook's kernel also while the notebook starts one), `idle`, `busy` or `dead`. The state follows the kernel's own notes: it is `busy` while a run executes. A notebook's handle also follows its notebook: it is `dead` the moment the notebook's stop key is pressed, before the backend's note arrives.

### `kernel:on(event, fn)`

Subscribes `fn` to an event of the handle and returns a function that unsubscribes it (it may be called again). An event name that is not one of the following raises an error. See Events.

## The handle

`start` gives, and `find` and `list` return, a handle with these fields (all strings but `notebook`):

| field | |
|---|---|
| `id` | the handle's own id, unique in this editor |
| `backend` | `local`, or the alias of the remote |
| `name` | the kernelspec that really started (`python3`, `julia-1.10`) |
| `display_name` | its name for people (`Python 3 (ipykernel)`) |
| `language` | the kernel's language (`python`) |
| `notebook` | the notebook's buffer (a number) when the kernel is a notebook's, nil when it is the API's own |

## Outputs

An output has the shape nbformat gives it, so code that reads a notebook's outputs reads these:

| `output_type` | fields |
|---|---|
| `stream` | `name` (`stdout` or `stderr`), `text` |
| `execute_result` | `execution_count`, `data` (mime type to value), `metadata` |
| `display_data` | `data`, `metadata`, and `transient` (with `display_id`) when the output created a display that can be updated |
| `error` | `ename`, `evalue`, `traceback` (a list of lines, with the kernel's colors in them) |

Images and other rich data arrive in `data` under their mime type, base64 for the binary ones, exactly as the kernel sent them. Nothing is drawn: showing an output is the script's business.

## Events

`kernel:on(event, fn)`:

| event | `fn` is called with | when |
|---|---|---|
| `status` | the state: `starting`, `idle`, `busy` or `dead` | the state changes |
| `restart` | `{name, language}` of the new kernel | a new kernel process replaced the old one, whoever asked for it (the API's `restart` or any other way) |
| `exit` | the reason | the kernel went dead, once per time: `died` (it exited by itself), `stopped` (it was stopped), `shutdown` (`shutdown` closed it), `closed` (a notebook's buffer was wiped), `backend` (the backend process exited), `failed` (a restart found no kernel to start) |

A dead handle revived by `restart` can die again and fire `exit` again. The runs that were pending at an `exit` have ended before it is delivered.

## What the API does not do

- It has no document API: nothing that reads, edits, saves or opens a notebook, a cell or a buffer. A notebook's cells keep their own outputs, and nothing a script runs touches them, even when it runs on the notebook's kernel.
- It adds no keymap and no command, and draws nothing: no inline output, no virtual text, no REPL window. The recipe in [scripts.md](scripts.md) shows how a few lines of your own binds send-line, send-selection and send-cell to the API and prints into a scratch buffer.
- It does not answer `input()`: a kernel started here has no stdin, so `input()` raises as it does in a notebook.
- It does not start a backend process of its own: the kernels run in the plugin's backend (`jupynvim-core`), local or remote, and the connection files and cleanup are the ones notebooks use.

## See also

- [scripts.md](scripts.md): send a line, a selection or a `# %%` cell from a script buffer.
- [PROTOCOL.md](PROTOCOL.md): the backend's wire protocol, generated from its source, for a client that is not Lua.
