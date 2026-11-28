# jupynvim-core protocol

This file is generated from `core/src/rpc/mod.rs` and is not edited by hand. Regenerate it with `cd core && JUPYNVIM_WRITE_PROTOCOL=1 cargo test --release -p jupynvim-core protocol_doc`.

Protocol version: 1

## Transport

`jupynvim-core` speaks msgpack-RPC on its standard input and output. A frontend starts the process and exchanges messages with it on those two streams; for a remote backend the same bytes travel through the ssh session. Nothing else is written to stdout: the backend's log goes to `core.log`.

- Framing: each message is a 4-byte big-endian length, then one msgpack value of that many bytes.
- A request is `[0, msgid, method, [params]]` and its response is `[1, msgid, error, result]`: `error` is a string when the request failed (`result` is then nil) and nil when it succeeded.
- A notification is `[2, method, [params]]`. The backend sends the notifications listed below and never sends a request. A frontend may send any method as a notification too: the method runs and its answer is dropped.
- The params are one map of named params in a one-item array. A method with no params takes an empty map. A binary value in the params reaches the handler as a base64 string, except the `buffers` of `widget_update` and `widget_custom`, which stay binary. Results and notification payloads are maps, arrays, strings, numbers, booleans and nil; binary data in them is base64 text (fields such as `content_b64`, `data_b64` and `escape_b64`, and the `data` of a widget model's `buffers`), with two exceptions: the `buffers` of `widget_event`, and raster images in a map named `data`. A member `image/png`, `image/jpeg`, `image/gif`, `image/webp` or `image/bmp` of a map named `data`, at any depth (an output's data, an update's data, the outputs of an Output widget in a widget's state, a map named `data` inside metadata), is msgpack bin of the image's bytes when its text, white space aside, is standard base64 with its padding and no stray bits, of bytes that start with an image signature (PNG, JPEG, GIF87a or GIF89a, RIFF....WEBP, a BMP file header); any other value of such a member comes as the notebook has it, except a string that itself starts with such a signature, which comes as a list of that one string (nbformat's form of a text in lines), so that a frontend that writes the member back as base64 of bytes and as text otherwise gets the notebook's text again. What a script's kernel answers is never converted: `code_event` and the results of `complete` and `inspect` carry the kernel's values exactly as it sent them, base64 text with its line end.
- Requests run concurrently and may be answered in any order, with two exceptions. The calls of one session that change or save its notebook (`update_cell_source`, `set_cell_type`, `insert_cell`, `delete_cell`, `move_cell`, `replace_cells`, `clear_outputs`, `clear_cell_output`, `save` and `save_as`) take turns in the order they arrive, and so do its runs (`execute`, `execute_silent` and `execute_code`), a line apart: each call starts once the one ahead of it in its line has queued its answer, so they are answered in that order too. `widget_update` and `widget_custom` are handled by the reader itself, in arrival order, before it decodes the next message, so the kernel gets a frontend's widget messages in the order they were sent. A session's kernel starts (`start_kernel`, `restart_kernel` and the `start_kernel` an `open` carries) are numbered in the order they arrive, and the latest one wins: an earlier one that has not put its kernel in yet stops that kernel and fails.
- Most path params accept a leading `~/`, which is the home directory of the user the backend runs as, so a frontend need not know it for a remote backend. The rows say which do; the `cwd` of `proc_spawn` does not.
- The version of this protocol is the number above (`PROTOCOL_VERSION` in the backend). It is one more in the first release whose methods, params, results, notifications or event kinds differ from the previous release's. Call `hello` first: it returns this number as `protocol`, and a frontend that does not know it should send nothing else.

## Methods

### Connection

#### `hello`

The protocol version of this backend and the backend's own release. Call it first.

No params.

Result: A map with `protocol` (integer, the version this document describes) and `version` (string, the backend's release, such as `0.5.0`).

#### `ping`

Checks that the backend answers.

No params.

Result: The string `pong`.

### Notebooks

#### `open`

Opens a notebook file as a session. A path with no file is an empty notebook, which the first `save` creates. The saved widget state in the notebook's metadata becomes the session's widget models, dead until a kernel starts. A file that is not a notebook is an error. The session lives until `close` or until the backend exits.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The notebook file (a leading `~/` is the backend user's home). |
| `start_kernel` | map | no | Starts the session's kernel with the open: a map of the `start_kernel` params `kernel_name`, `python_path`, `language` and `auto_venv`. The reply does not wait for the start: `kernel_starting` tells which kernelspec starts, `kernel_start_done` how the start ended (the result or the error `start_kernel` would give) and `kernel_ready` when the kernel is idle. A start requested after the open is the newer one. |
| `stand_ins` | boolean | no | true: each image member of a `display_data` or `execute_result` output (`image/png`, `image/jpeg`, `image/gif`, `image/webp`, `image/bmp`, `image/svg+xml`) comes in the snapshot as a stand-in, a map, in place of its bytes (below), and `output_bytes` gives the bytes when the frontend wants them. Absent or false: the snapshot is as it was before stand-ins, every member whole, a raster one as msgpack bin. A backend that predates the flag ignores it and sends the bytes, so a frontend takes both. |

Result: A map with `session_id` (string, the id every other notebook, kernel and widget method takes), `snapshot` (map, the session as it stands): `id` (the session id), `path` (string), `cells` (array of maps with `id`, `cell_type` (`code`, `markdown` or `raw`), `source`, `execution_count` (integer or nil), `outputs` (array of nbformat output maps) and `metadata`), `kernel_name` (string or nil, the notebook's kernelspec name), `metadata` (the notebook's metadata map) and `widgets` (array of widget models: `model_id`, `model_name`, `model_module`, `model_module_version`, `state` (map), `buffers` (array of maps with `encoding` (`base64`), `path` and `data`) and `live` (true while the session's current kernel owns the model)), and `kernel_start` (the string `started`, only when the params carried a `start_kernel`). With `stand_ins`, an image member of an output in `snapshot.cells[].outputs[].data` is `{ jnv_ref = { cell_id, index, mime }, format, w, h, bytes, sum [, inline] }`: `jnv_ref` names the member for `output_bytes` (`cell_id` the cell's id, `index` the output's place in the cell's outputs from 1, `mime` the member's type), `format` is the type as a number (1 PNG, 2 JPEG, 3 GIF, 4 WebP, 5 BMP, 6 SVG), `w` and `h` the size in pixels as the image shows (the orientation of a JPEG applied; an SVG's from its root element; a member whose size cannot be read stays whole), `bytes` the size of the member's data (a raster's decoded size, counted from its base64 text without decoding it, an upper bound when the text holds white space inside a line; an SVG's text length), `sum` 16 hex digits that name the member's text (xxh3-64 of its length, its first 4096 and its last 4096 bytes), and `inline` the member's text itself when it is at most 4096 bytes. The model and `save` never hold a stand-in: it exists only in this answer.

#### `restore_session`

Makes a session from the frontend's own copy of a notebook, so its unsaved edits and outputs survive a backend that was replaced: every value is the frontend's, and no kernel is started. The file at `path` is read once, only to keep its form for what the copy did not change (key order, `1.0` against `1`, the line breaks and list form of image data): a cell pairs with the file's cell of the same id, else with the one its `file_index` names. A missing or blank file, one that is not a JSON object, and anything that is not a regular file at the path (a pipe, a device) are not used, and the read never waits. The file is written only by a later `save`. Errors name what is wrong: `cells array required`, `cell <i>: cell_type must be code, markdown or raw`, `cell <i>: ...` for a field of the wrong type, `metadata must be an object` and `int_patches <j>: ...`.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The notebook file the session saves to (a leading `~/` is the backend user's home). |
| `cells` | array | yes | The cells in order: maps with `cell_type` (`code`, `markdown` or `raw`), `id` (string; an empty one, one that starts with `new_` or one that repeats an earlier cell's gets a fresh id), `source` (string, or array of strings that are joined), `execution_count` (integer or nil), `outputs` (array of nbformat output maps, kept for code cells only; a key that starts with `_` is dropped, and an empty array for `data`, `metadata` or `transient` is an empty map), `metadata` (map), `extra` (map, the cell's other nbformat fields, such as `attachments`) and `file_index` (integer, the place the cell had in the file the frontend read, carried through its inserts, deletes and moves). An empty list is one new empty code cell. |
| `metadata` | map | no | The notebook's metadata (an empty array is an empty map). |
| `nbformat` | integer | no | Default 4. |
| `nbformat_minor` | integer | no | Default 5. |
| `int_patches` | array | no | Numbers to put back exactly, for those a msgpack encoder writes as other numbers: pairs of a path (an array that starts with `metadata` or `cells`, then keys (strings) and positions (integers)) and the number's decimal text. The number at the path is replaced by the text's value (an integer, else a finite float). |

Result: A map with `session_id` (string, as `open` gives it), `ids` (array of strings, the cell ids in order, a fresh one where the cell's own was replaced) and `unresolved` (only when not empty: an array of `{ cell_id, index, mime }`, each a place of the model whose image member was a stand-in the file no longer holds; the member is left out of the session). An image member that is a stand-in (an `open` with `stand_ins`) is read back from the file: its `inline`, else the member at the place its `jnv_ref` names whose text has its `sum`, else the first member of that type with that `sum`.

#### `close`

Closes a session: its kernel, if any, is killed (no `kernel_event` tells of that exit) and the session is forgotten. No widget message reaches the kernel from now on. A session that is not open is not an error.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map with `ok` (true).

#### `snapshot`

The session as it stands now: the same map `open` returns as `snapshot`. Error: `session not found`.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: The snapshot map described under `open` (`id`, `path`, `cells`, `kernel_name`, `metadata`, `widgets`).

#### `output_bytes`

The bytes of image members that `open` with `stand_ins` answered as stand-ins, read under the notebook's read lock, so each item is the member at that moment. Error: `session not found`, `refs required`.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `refs` | array | yes | The members, each the `jnv_ref` of a stand-in (`{ cell_id, index, mime }`) or the array `[cell_id, index, mime]`. |

Result: A map with `items` (array, one per ref and in the same order): a raster member exactly as an open without `stand_ins` sends it (msgpack bin of its bytes, or its text by the rule of the introduction), an SVG's text as a string, or nil for a member that is no longer there (its output cleared, its cell deleted or run again, an index past the end, a ref that is not understood).

#### `update_cell_source`

Replaces a cell's source. Error: `cell <id> not found`.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cell_id` | string | yes | The cell's id, as in the snapshot's `cells`. |
| `source` | string | yes | The new source text, whole. |

Result: A map with `ok` (true).

#### `set_cell_type`

Changes a cell's type. A cell that becomes markdown or raw loses its outputs and execution count.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cell_id` | string | yes | The cell's id, as in the snapshot's `cells`. |
| `cell_type` | string | yes | `code`, `markdown` or `raw`. Any other text is `code`. |

Result: A map with `ok` (true).

#### `insert_cell`

Inserts an empty cell.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `after_index` | integer | no | The index of the cell to insert after (from 0). Absent: the new cell goes first. At or past the last index: it goes last. |
| `cell_type` | string | no | `code` (the default), `markdown` or `raw`. |

Result: A map with `cell_id` (string, the new cell's id).

#### `delete_cell`

Removes a cell. A notebook is never empty: removing the last cell leaves one new empty code cell.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cell_id` | string | yes | The cell's id, as in the snapshot's `cells`. |

Result: A map with `ok` (true).

#### `move_cell`

Moves a cell down (positive `delta`) or up (negative). The move stops at the first or last place.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cell_id` | string | yes | The cell's id, as in the snapshot's `cells`. |
| `delta` | integer | no | How many places to move. Default 0. |

Result: A map with `new_index` (integer, the cell's index after the move).

#### `replace_cells`

Replaces the whole cell list from the frontend's buffer. A cell whose `id` is known keeps its outputs and execution count (a changed type clears them). A cell whose `id` is empty or starts with `new_` is created with a fresh id. A cell whose `id` is unknown is created with that id. A cell missing from the list is dropped. An empty list leaves one new empty code cell.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cells` | array | yes | The cells in their new order: maps with `id` (string), `cell_type` (string, default `code`) and `source` (string, default empty). |

Result: A map with `ids` (array of strings, the cell ids in the new order).

#### `clear_outputs`

Clears the outputs, the execution count and the execution timing of every cell.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map with `ok` (true).

#### `clear_cell_output`

Clears the outputs, the execution count and the execution timing of one cell. An unknown id does nothing.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cell_id` | string | yes | The cell's id, as in the snapshot's `cells`. |

Result: A map with `ok` (true).

#### `save`

Writes the notebook to the path it was opened from, with the widget state its views reach. Refused while the backend is exiting, and for a session that has no file (a `kernel_open` session): the error says so and nothing is written.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map with `ok` (true).

#### `save_as`

Writes the notebook to another file. The session keeps its own path: a later `save` writes the original file.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `path` | string | yes | The file to write (a leading `~/` is the backend user's home). |

Result: A map with `ok` (true).

### Kernels

#### `list_kernels`

Lists the kernelspecs of the machine: the usual Jupyter kernelspec directories, the conda environments, and, with `dir`, the project environments found walking up from that directory (`.venv`, `venv`, `env` and Pixi's default environment). Sorted by display name.

| param | type | required | meaning |
|---|---|---|---|
| `dir` | string | no | A notebook's directory (a leading `~/` is the backend user's home). |

Result: An array of kernelspec maps: `name`, `path` (the kernelspec's directory), `argv` (array of strings, with a `{connection_file}` placeholder), `display_name`, `language`, `interrupt_mode` (string or nil), `env` (map of strings), `metadata` (map, or nil when the kernelspec has none) and, for a kernelspec whose interpreter cannot be found, `broken` (map with `path`, the interpreter as argv names it, and `reason`, `missing` or `not on PATH`).

#### `kernel_open`

Opens a session that is only a kernel, with no notebook and no file, running in a directory: the kernel of a script. `start_kernel` gives it a kernel with the `language` or `kernel_name` of the request. Errors: `cwd required` and `no such directory: <path>`.

| param | type | required | meaning |
|---|---|---|---|
| `cwd` | string | yes | The directory the kernel runs in (a leading `~/` is the backend user's home). |

Result: A map with `session_id` (string).

#### `start_kernel`

Starts a kernel for the session and tells it with a `started` kernel_event before any event of the new kernel. A kernel the session already has is killed and replaced. The kernelspec is `python_path` when it is given; else a project environment of the notebook's directory when `auto_venv` is true, a kernel name is not given and the language is Python; else `kernel_name`, else the notebook's own kernelspec name, else the language's usual kernel (`python3`, `julia`, `ir`). A name that no kernelspec has exactly is tried as the start of a longer name (`julia` finds `julia-1.12`), then by language (the first kernelspec of that language). An environment with no ipykernel gets it installed first, and `user_message` notes tell of that. The kernel runs in the notebook's directory, or in the `cwd` of a `kernel_open` session. The widget models of the previous kernel become dead (a `reset` widget_event). A kernelspec whose interpreter cannot be found never starts: one that was asked for (`kernel_name`, `python_path`) fails with `kernel '<name>' cannot start: <path> is missing` (or `<name> was not found on PATH`), and one chosen by default is passed over for the next one that works (the result's `replaced` names it), or the start fails with `no working kernel for '<name>': '<n>' <path> is <reason>` (one such part for each, joined by `; `). A start that a newer start of the session overtook, or whose session was closed, stops its kernel and fails with `a newer kernel start replaced this one` (or `the notebook was closed while its kernel started`). `kernel_ready` follows when the kernel is idle. Error: `no kernelspec found for '<name>' (and no fallback by language)`.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `python_path` | string | no | A Python interpreter to run `ipykernel_launcher` with; no kernelspec is needed. A path under a `.pixi` directory is named `pixi-python`, any other `venv-python`. |
| `kernel_name` | string | no | The kernelspec name to start. |
| `language` | string | no | The language to start when the session's notebook has none (a `kernel_open` session has none): `python`, `julia`, `r` or any language a kernelspec declares. |
| `auto_venv` | boolean | no | Prefer the project environment closest to the notebook's directory when no kernel name is given. Default false. |
| `start_gen` | integer | no | Not sent by a frontend: the backend's reader sets it when the request arrives, to the number of this start among the session's starts (a value sent is replaced). Starts are numbered in arrival order, so the one sent last wins. |

Result: A map with `kernel_name` (string, the kernelspec that started), `language` (string), `argv` (array of strings, the launch command), `kernel_id` (string, the kernel's id, which `kernel_ready` names) and, when a default choice passed over a kernelspec that cannot start, `replaced` (map with `kernel_name`, `path` and `reason`, as `broken` in `list_kernels`).

#### `stop_kernel`

Kills the session's kernel and tells it with a `stopped` kernel_event. None of the kernel's events reach a cell afterwards. Script runs still pending get no `done`: the `stopped` note ends them. The widget models stay, dead. A session with no kernel is not an error.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map with `ok` (true).

#### `interrupt_kernel`

Sends the kernel an interrupt request. The answer only says that it was sent: the interrupted run ends with its own events. A session with no kernel does nothing.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map with `ok` (true).

#### `restart_kernel`

Stops the session's kernel (an error of the stop is ignored) and starts a new one with the same params as `start_kernel`. It tells `started` and no `stopped`. Script runs still pending get no `done`: the `started` note ends them.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `python_path` | string | no | As in `start_kernel`. |
| `kernel_name` | string | no | As in `start_kernel`. |
| `language` | string | no | As in `start_kernel`. |
| `auto_venv` | boolean | no | As in `start_kernel`. |
| `start_gen` | integer | no | As in `start_kernel`. A restart that a newer start overtook before its stop ran stops nothing and fails with `a newer kernel start replaced this one`. |

Result: As `start_kernel`: a map with `kernel_name`, `language`, `argv`, `kernel_id` and, when it applies, `replaced`.

#### `kernel_status`

The session's kernel, if it has one, and what it is doing. The `state` is the last one a `kernel_event` told.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map. With a kernel: `running` (true), `kernel_name`, `display_name`, `language` and `state` (`idle` or `busy`). Without one: `running` (false) and `state` (`none`).

### Execution

#### `execute`

Runs a cell's current source on the session's kernel. The run's events come as `cell_event` notifications for that cell, and the notebook keeps its outputs. Errors: `kernel not started` and `cell not found`. A kernel gets one run at a time: the backend writes this run to the kernel once the kernel's run before it is over (its idle status, or its reply and then one second when no idle status comes); the answer does not wait for that.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `cell_id` | string | yes | The cell's id, as in the snapshot's `cells`. |

Result: A map with `msg_id` (string, the id of the execute request).

#### `execute_silent`

Runs code on the kernel with no cell, silent and out of the history: no output, no execution count, no Out cache. For setup code. The kernel's `status` changes still come as `kernel_event` notes, and the reply as a `global` one. Error: `kernel not started`. A kernel gets one run at a time: the backend writes this run to the kernel once the kernel's run before it is over (its idle status, or its reply and then one second when no idle status comes); the answer does not wait for that.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `code` | string | yes | The code to run. |

Result: A map with `msg_id` (string).

#### `execute_code`

Runs code for a script: `execute` with no cell. The run is named by `exec_id`, which the frontend picks before the request so that an event that beats the answer is not lost. Its events come as `code_event` notifications, in order, ending with one `done`. The notebook is never touched. Errors: `kernel not started`, `exec_id required` and `code required`. A kernel gets one run at a time: the backend writes this run to the kernel once the kernel's run before it is over (its idle status, or its reply and then one second when no idle status comes); the answer does not wait for that.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `code` | string | yes | The code to run. |
| `exec_id` | string | yes | The run's id, chosen by the frontend and echoed in every `code_event` of the run. |
| `store_history` | boolean | no | Count the run in the kernel's history and give it an execution count. Default true. |
| `silent` | boolean | no | Ask the kernel to broadcast no output. Default false. |

Result: A map with `msg_id` (string, the id of the execute request).

#### `complete`

Asks the kernel for completions at a cursor position. With `if_idle`, answers `{status: "busy"}` at once while a run is in flight on the kernel, asking it nothing: the kernel reads its shell socket only between runs, so a request made during a run waits for the run. Errors: `kernel not started`, and `complete_request timed out` after 2 seconds.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `code` | string | yes | The text before and after the cursor. |
| `cursor_pos` | integer | yes | The cursor's offset in `code`, in characters (the Jupyter `cursor_pos`). |
| `if_idle` | boolean | no | Answer `{status: "busy"}` at once, without a request to the kernel, while a run is in flight on it (a run the backend gave the kernel whose idle status and reply have not both come). Default false: the request is made whatever the kernel is doing. |

Result: The kernel's `complete_reply`: a map with `status`, `matches` (array of strings), `cursor_start`, `cursor_end` and `metadata`; or, with `if_idle` while a run is in flight, a map with `status` "busy" alone.

#### `inspect`

Asks the kernel for the documentation of the object at a cursor position. With `if_idle`, answers `{status: "busy"}` at once while a run is in flight on the kernel, asking it nothing: the kernel reads its shell socket only between runs, so a request made during a run waits for the run. Errors: `kernel not started`, and `inspect_request timed out` after 2 seconds.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `code` | string | yes | The text before and after the cursor. |
| `cursor_pos` | integer | yes | The cursor's offset in `code`, in characters (the Jupyter `cursor_pos`). |
| `detail_level` | integer | no | 0 (the default) for a short answer, 1 for the full one. |
| `if_idle` | boolean | no | Answer `{status: "busy"}` at once, without a request to the kernel, while a run is in flight on it (a run the backend gave the kernel whose idle status and reply have not both come). Default false: the request is made whatever the kernel is doing. |

Result: The kernel's `inspect_reply`: a map with `status`, `found` (boolean), `data` (map of MIME type to text) and `metadata`; or, with `if_idle` while a run is in flight, a map with `status` "busy" alone.

### Widgets

#### `widget_update`

A change of a widget by the frontend (a slider drag, a text edit), with the binary buffers that go with it. It is applied to the session's model at once and sent to the kernel as a comm update, or, while an update is in flight, held: the held changes are merged and sent as one update when the one in flight is done (the kernel went idle for it, or it is too old to wait for). The links the model is a source of (`jslink`, `jsdlink`) are followed: their changes come as `update` widget_events. A message handled by the reader, in arrival order. Errors: `no session`, `kernel not started` (the session has no kernel to send to), `unknown widget model <id>` and `widget <id> is not connected to a kernel`.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `model_id` | string | yes | The widget model's id (the comm id). |
| `state` | map | no | The changed state keys. An empty map, or an empty Lua table, which arrives as an empty array, counts as no state. |
| `buffer_paths` | array | no | One path (an array of keys and indexes into `state`) for each of `buffers`, in order. |
| `cell_id` | string | no | The cell that shows the widget: where the output of the kernel's callback goes. |
| `buffers` | array | no | The binary buffers (msgpack binary; a string is taken as its bytes), one for each of `buffer_paths`. |

Result: A map with `msg_id` (string or nil: the id of the comm message sent to the kernel, nil when nothing was sent now) and `queued` (boolean: true when the update waits behind the update in flight; false when it was sent, and also when it had nothing to apply).

#### `widget_custom`

A custom message from the frontend to a widget (a button click), with its buffers. It is never merged into the model's state. Handled by the reader like `widget_update`, with the same errors.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |
| `model_id` | string | yes | The widget model's id (the comm id). |
| `content` | any | no | The message body. Default nil. |
| `cell_id` | string | no | The cell that shows the widget: where the output of the kernel's callback goes. |
| `buffers` | array | no | The binary buffers of the message (msgpack binary; a string is taken as its bytes). |

Result: A map with `msg_id` (string, the id of the comm message sent to the kernel).

#### `widget_state`

Every widget model of the session, in the shape of the snapshot's `widgets`.

| param | type | required | meaning |
|---|---|---|---|
| `session_id` | string | yes | The session: the `session_id` that `open` or `kernel_open` returned. |

Result: A map with `models` (array of widget models sorted by `model_id`: `model_id`, `model_name`, `model_module`, `model_module_version`, `state`, `buffers` and `live`, as under `open`).

### Graphics

#### `kitty_attach`

Tells the backend how Kitty graphics escape sequences reach the user's terminal. Local mode writes them to a tty of the backend's machine. Remote mode returns them in the answers, for the frontend to write to its own terminal. A frontend calls it once, before any other `kitty_` method.

| param | type | required | meaning |
|---|---|---|---|
| `remote` | boolean | no | Remote mode. Default false. |
| `tty` | string | no | The tty to write to in local mode. Default `/dev/tty`. Error: `cannot open tty <path>`. |

Result: A map with `ok` (true) and `remote` (boolean, the mode now in force).

#### `kitty_write`

Writes escape bytes the frontend made (libjupynvim encodes the image escapes) as they are: to the tty of local mode, or back to the frontend in remote mode, which writes them to its own terminal. Errors: `data required`, `kitty_attach not called`.

| param | type | required | meaning |
|---|---|---|---|
| `data` | binary | yes | The bytes to write, msgpack bin (a string is taken as its bytes). |

Result: A map with `ok` (true) and `bytes` (integer, how many bytes there were), and in remote mode `escape_b64` (string, the bytes as base64, for the frontend to write).

#### `kitty_transmit_only`

Transmits a PNG with no placement (`a=t`), for the direct-placement renderer and for GIF frames.

| param | type | required | meaning |
|---|---|---|---|
| `image_id` | integer | yes | The terminal image id, chosen by the frontend. |
| `png_b64` | string | yes | The PNG file, base64. |

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

#### `kitty_transmit_virtual`

Transmits a PNG and registers it for Unicode-placeholder placement (`a=T, U=1`).

| param | type | required | meaning |
|---|---|---|---|
| `image_id` | integer | yes | The terminal image id, chosen by the frontend. |
| `png_b64` | string | yes | The PNG file, base64. |
| `cols` | integer | yes | Width in terminal cells. |
| `rows` | integer | yes | Height in terminal cells. |

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

#### `kitty_place_virtual`

Asserts the one explicit virtual placement of an image already transmitted (`a=d,d=i`, then `a=p,U=1,p=1`). No image data moves. Heals placements lost to deletes.

| param | type | required | meaning |
|---|---|---|---|
| `image_id` | integer | yes | The terminal image id, chosen by the frontend. |
| `cols` | integer | yes | Width in terminal cells. |
| `rows` | integer | yes | Height in terminal cells. |

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

#### `kitty_place`

Places an image already transmitted (`a=p`). With both `screen_row` and `screen_col` the cursor is saved, moved, the image placed and the cursor restored in one write.

| param | type | required | meaning |
|---|---|---|---|
| `image_id` | integer | yes | The terminal image id, chosen by the frontend. |
| `placement_id` | integer | yes | The placement's id, chosen by the frontend. |
| `cols` | integer | yes | Width in terminal cells. |
| `rows` | integer | yes | Height in terminal cells. |
| `screen_row` | integer | no | The terminal row to place at. |
| `screen_col` | integer | no | The terminal column to place at. |

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

#### `kitty_clear_image`

Deletes an image and its placements (`a=d, d=I`), or, with `placement_id`, only that placement.

| param | type | required | meaning |
|---|---|---|---|
| `image_id` | integer | yes | The terminal image id, chosen by the frontend. |
| `placement_id` | integer | no | The one placement to delete; the image data stays. |

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

#### `kitty_clear_visible`

Clears the visible placements and keeps the image data (`a=d, d=a`).

No params.

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

#### `kitty_clear_all`

Deletes every image and placement (`a=d, d=A`).

No params.

Result: A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.

### Files

#### `fs_list`

Lists a directory: directories first, then by name. Entries ignored by the `.gitignore` files of the enclosing git repository are marked, not left out.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The directory (a leading `~/` is the backend user's home). |

Result: A map with `path` (string, as the backend spells it) and `entries` (array of maps with `name`, `kind` (`dir`, `file`, or `link` for a symlink that does not lead to a directory, a broken one included; a symlink to a directory is `dir`) and `ignored` (boolean)).

#### `fs_stat`

Describes a path without following a final symlink.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The path (a leading `~/` is the backend user's home). |

Result: A map with `kind` (`dir`, `link` or `file`), `size` (integer, bytes), `mode` (integer, the permission bits), `mtime` (integer, seconds since the epoch) and `path` (string, as the backend spells it: a leading `~` is the backend user's home, so `~/x` and `/home/u/x` are one name).

#### `fs_read`

Reads a whole file.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The file (a leading `~/` is the backend user's home). |

Result: A map with `content_b64` (string, the file's bytes, base64) and `size` (integer, bytes).

#### `fs_write`

Writes a whole file, creating missing parent directories. Refused while the backend is exiting, and then nothing changes.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The file (a leading `~/` is the backend user's home). |
| `content_b64` | string | yes | The file's bytes, base64. |

Result: A map with `ok` (true) and `size` (integer, bytes written).

#### `fs_mkdir`

Creates a directory. Refused while the backend is exiting.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The directory (a leading `~/` is the backend user's home). |
| `parents` | boolean | no | Create the missing parents too. Default true; false fails when the parent is missing. |

Result: A map with `ok` (true).

#### `fs_rm`

Removes a file, a symlink or a directory. A symlink to a directory is removed as a link. Refused while the backend is exiting.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The path (a leading `~/` is the backend user's home). |
| `recursive` | boolean | no | Remove a directory with what is in it. Default false: a directory with files in it fails. |

Result: A map with `ok` (true).

#### `fs_rename`

Renames or moves a file or directory. Refused while the backend is exiting.

| param | type | required | meaning |
|---|---|---|---|
| `src` | string | yes | The path to move (a leading `~/` is the backend user's home). |
| `dst` | string | yes | Where it goes (a leading `~/` is the backend user's home). |

Result: A map with `ok` (true).

#### `fs_realpath`

Resolves a path to its canonical absolute form. Error: the path does not exist.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The path (a leading `~/` is the backend user's home). |

Result: A map with `path` (string, the canonical path).

#### `fs_watch`

Watches a path with the operating system's file events. Changes come as `fs_event` notifications until `fs_unwatch`.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The file or directory (a leading `~/` is the backend user's home). |
| `recursive` | boolean | no | Watch the directories below too. Default true. |

Result: A map with `watcher_id` (integer, for `fs_unwatch` and every `fs_event`) and `path` (string).

#### `fs_unwatch`

Stops a watch. An id that is not watching is not an error.

| param | type | required | meaning |
|---|---|---|---|
| `watcher_id` | integer | yes | The `watcher_id` that `fs_watch` returned. |

Result: A map with `ok` (true).

### Processes

#### `proc_spawn`

Runs a command on a pseudo-terminal, for a terminal or a tool on the backend's machine. Its output comes as `proc_event` `stdout` notifications and its end as one `exit`. The child inherits the backend's environment.

| param | type | required | meaning |
|---|---|---|---|
| `cmd` | string | yes | The program to run. |
| `args` | array | no | Its arguments (strings). |
| `cwd` | string | no | The working directory. Default the backend user's home. |
| `cols` | integer | no | Terminal width. Default 80. |
| `rows` | integer | no | Terminal height. Default 24. |
| `env` | map | no | Environment variables (strings) added to the inherited ones, replacing the same names. |

Result: A map with `pid` (integer, the backend's own number for the process: it is not the operating system's), `cols` and `rows`.

#### `proc_stdin`

Sends bytes to a process's terminal, as typed input. Error: `no process <pid>`.

| param | type | required | meaning |
|---|---|---|---|
| `pid` | integer | yes | The process: the `pid` that `proc_spawn` returned (the backend's own number, not the operating system's). |
| `data_b64` | string | yes | The bytes, base64. |

Result: A map with `ok` (true).

#### `proc_resize`

Resizes a process's terminal. Error: `no process <pid>`.

| param | type | required | meaning |
|---|---|---|---|
| `pid` | integer | yes | The process: the `pid` that `proc_spawn` returned (the backend's own number, not the operating system's). |
| `cols` | integer | no | Terminal width. Default 80. |
| `rows` | integer | no | Terminal height. Default 24. |

Result: A map with `ok` (true).

#### `proc_kill`

Kills a process. Its `exit` proc_event follows. Error: `no process <pid>`.

| param | type | required | meaning |
|---|---|---|---|
| `pid` | integer | yes | The process: the `pid` that `proc_spawn` returned (the backend's own number, not the operating system's). |

Result: A map with `ok` (true).

#### `run`

Runs a command to its end, with no terminal and no input, and answers with its output. For short checks such as `command -v`. The backend's environment is inherited. Error: the command cannot be started.

| param | type | required | meaning |
|---|---|---|---|
| `argv` | array | yes | The program and its arguments (strings); not empty. |
| `cwd` | string | no | The working directory (a leading `~/` is the backend user's home). Ignored when it does not exist. |

Result: A map with `code` (integer, the exit code, -1 when a signal ended it), `stdout` (string) and `stderr` (string); bytes that are not UTF-8 are replaced.

### Search

#### `search`

Searches the lines of the files below a directory, like ripgrep: in parallel, honoring the `.gitignore` files of a git repository, following symlinks, skipping files over 2,000,000 bytes and files whose first 1,024 bytes hold a NUL. A newer `search` or `search_stream` makes an older walk stop early, and the older one then answers with what it had.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The directory to search (a leading `~/` is the backend user's home). |
| `pattern` | string | yes | The regular expression (Rust `regex` syntax), matched against each line. An invalid one is the error `bad regex: ...`. |
| `max` | integer | no | Stop after this many matches. Default 2000 for `search`, 1000 for `search_stream`. |
| `case_sensitive` | boolean | no | Match case. Default false. |
| `fixed_string` | boolean | no | Take `pattern` as plain text, not a regular expression. Default false. |
| `hidden` | boolean | no | Also search hidden files and directories. Default false. |
| `excludes` | array | no | File and directory names (strings) to skip wherever they occur. |

Result: A map with `matches` (array of maps with `path` (string), `line` (integer, from 1), `col` (integer, the byte offset of the match in the line, from 1) and `text` (string, the line)) and `truncated` (boolean, true when `max` was reached).

#### `search_stream`

`search` that answers at once and sends the matches as `search_event` notifications while the walk runs, in batches of at most 100 (a batch that is not full is sent after 60 ms with no new match), then one note with `done`. A newer search makes this walk stop early; its `done` still comes.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The directory to search (a leading `~/` is the backend user's home). |
| `sid` | integer | no | The search's id, chosen by the frontend and echoed in every `search_event`. Default 0. |
| `pattern` | string | yes | The regular expression (Rust `regex` syntax), matched against each line. An invalid one is the error `bad regex: ...`. |
| `max` | integer | no | Stop after this many matches. Default 1000. |
| `case_sensitive` | boolean | no | Match case. Default false. |
| `fixed_string` | boolean | no | Take `pattern` as plain text, not a regular expression. Default false. |
| `hidden` | boolean | no | Also search hidden files and directories. Default false. |
| `excludes` | array | no | File and directory names (strings) to skip wherever they occur. |

Result: A map with `started` (true) and `sid` (integer, echoed). The matches follow as `search_event` notes.

#### `find_files`

Lists the files below a directory, for a file picker, honoring `.gitignore`, `.ignore` and the repository's exclude file. Directories named in `excludes` are not entered, and are reported in `pruned_dirs`.

| param | type | required | meaning |
|---|---|---|---|
| `path` | string | yes | The directory (a leading `~/` is the backend user's home). |
| `max` | integer | no | Stop after this many files. Default 20000. |
| `hidden` | boolean | no | Include hidden files and directories. Default false. |
| `excludes` | array | no | File and directory names (strings) to skip. |

Result: A map with `root` (string, the directory as the backend spells it), `files` (array of strings, paths relative to `root`), `pruned_dirs` (array of strings, the relative paths of the directories skipped because their names were in `excludes`; at most 5000) and `truncated` (boolean, true when `max` was reached).

### Language servers

#### `lsp_start`

Starts a language server on the backend's machine and relays its messages: the backend owns the `Content-Length` framing, and the frontend sends and receives plain JSON-RPC maps. Each message of the server comes as an `lsp_message`; its stderr goes to the backend's log. `lsp_stop` kills it. Error: the command cannot be started.

| param | type | required | meaning |
|---|---|---|---|
| `cmd` | array | yes | The server's argv (strings); not empty. |
| `cwd` | string | no | The working directory (a leading `~/` is the backend user's home). Ignored when it does not exist. |
| `env` | map | no | Environment variables (strings) added to the inherited ones. |

Result: A map with `lsp_id` (integer, the server's handle).

#### `lsp_send`

Sends one JSON-RPC message to a language server. Error: `no lsp <id>`.

| param | type | required | meaning |
|---|---|---|---|
| `lsp_id` | integer | yes | The `lsp_id` that `lsp_start` returned. |
| `message` | any | yes | The JSON-RPC request, response or notification, as a map. |

Result: A map with `ok` (true).

#### `lsp_stop`

Kills a language server. Its last `lsp_message` carries `exit`. An id that is not running is not an error.

| param | type | required | meaning |
|---|---|---|---|
| `lsp_id` | integer | yes | The `lsp_id` that `lsp_start` returned. |

Result: A map with `ok` (true).

## Notifications

#### `backend_info`

The backend's first frame, written before it reads any request, so nothing comes before it on the wire: who the process is and where it logs.

| field | type | meaning |
|---|---|---|
| `pid` | integer | The backend's process id. |
| `version` | string | The backend's release, as `hello` gives it. |
| `log` | string | The path of the backend's log file, or nil when it writes none. |

#### `cell_event`

An event of a cell's run (`execute`, or the callback of a widget the cell shows). The notebook already holds the event when it is sent. For `stream`, `display_data`, `execute_result` and `error`, `clear_first` (true) is added when the outputs were cleared first because a `clear_output` with `wait` came before.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `cell_id` | string | The cell the event belongs to. |
| `event` | map | A map with `kind` (see the table) and that kind's fields. |

| kind | field | type | meaning |
|---|---|---|---|
| `stream` | | | Text on stdout or stderr. Consecutive streams of one name join in the cell's outputs. |
| | `name` | string | `stdout` or `stderr`. |
| | `text` | string | The text, as the kernel sent it. |
| `display_data` | | | A display output. |
| | `data` | map | MIME type to content. |
| | `metadata` | map | The output's metadata. |
| | `transient` | map | Transient data: `display_id` when the output has a display handle. |
| `execute_result` | | | The value of the cell's last expression. |
| | `execution_count` | integer | The cell's execution count. |
| | `data` | map | MIME type to content. |
| `error` | | | An exception that ended the run. |
| | `ename` | string | The exception's name. |
| | `evalue` | string | The exception's value, as text. |
| | `traceback` | array | The traceback lines (strings, with ANSI colors). |
| `execute_input` | | | The kernel took the cell: its previous outputs are gone and the execution count is set. |
| | `execution_count` | integer | The cell's new execution count. |
| `status` | | | The kernel's state around this request. |
| | `state` | string | `busy`, `idle` or `starting`. |
| `execute_reply` | | | The kernel's reply to the request. |
| | `status` | string | `ok`, `error` or `aborted` (a kernel of the older protocol writes `abort`). |
| | `execution_count` | integer | The reply's execution count. |
| `clear_output` | | | The kernel asked to clear the cell's outputs. |
| | `wait` | boolean | True: the outputs are cleared when the next output comes, not now. |
| `kernel_info` | | | The kernel's `kernel_info_reply` to a request of a cell. The backend makes no such request, so none is sent today. |
| | `info` | map | The reply's content. |
| `update_display_data` | | | An update of a display handle, which may show in any cell. |
| | `display_id` | string | The display handle. |
| | `data` | map | MIME type to content. |
| | `metadata` | map | The output's metadata. |
| | `cells` | array | The ids (strings) of every cell whose outputs it changed. |

#### `code_event`

An event of a script run (`execute_code`), in order, ending with one `done`. `execute_input`, the busy and idle statuses and the reply are not events of the run: they only decide `done`, which comes when both the reply and the idle status are in (an aborted reply ends the run at once). A run whose kernel is stopped, restarted or gone gets no `done`: the `kernel_event` that tells of that ends it.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `exec_id` | string | The run's id, as `execute_code` was given it. |
| `event` | map | A map with `kind` (see the table) and that kind's fields. |

| kind | field | type | meaning |
|---|---|---|---|
| `stream` | | | Text on stdout or stderr. |
| | `name` | string | `stdout` or `stderr`. |
| | `text` | string | The text, as the kernel sent it. |
| `display_data` | | | A display output. |
| | `data` | map | MIME type to content. |
| | `metadata` | map | The output's metadata. |
| | `transient` | map | Transient data: `display_id` when the output has a display handle. |
| `execute_result` | | | The value of the code's last expression. |
| | `execution_count` | integer | The run's execution count. |
| | `data` | map | MIME type to content. |
| | `metadata` | map | The output's metadata. |
| `error` | | | An exception that ended the run. |
| | `ename` | string | The exception's name. |
| | `evalue` | string | The exception's value, as text. |
| | `traceback` | array | The traceback lines (strings, with ANSI colors). |
| `clear_output` | | | The kernel asked to clear the run's outputs. |
| | `wait` | boolean | True: the outputs are cleared when the next output comes, not now. |
| `update_display_data` | | | An update of a display handle. Not sent when it names no display. |
| | `display_id` | string | The display handle to update. |
| | `data` | map | MIME type to content. |
| | `metadata` | map | The output's metadata. |
| `done` | | | The run is over. |
| | `status` | string | `ok`, `error` or `aborted`. |
| | `execution_count` | integer | The run's execution count (nil when it has none). |

#### `kernel_event`

A change of a session's kernel, or an event of the kernel that no cell and no run takes. `status` is sent only when the state changes (at most two for a run: busy, then idle). The state is `none` until a kernel is in.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `event` | map | A map with `kind` (see the table) and that kind's fields. |

| kind | field | type | meaning |
|---|---|---|---|
| `started` | | | A kernel is in the session (`start_kernel`, `restart_kernel`). It comes before any event of that kernel, and the state is `idle`. |
| | `kernel_name` | string | The kernelspec that started. |
| | `display_name` | string | Its display name. |
| | `language` | string | Its language. |
| `status` | | | The kernel's state changed. |
| | `state` | string | `busy` or `idle`. |
| `stopped` | none | | The kernel was stopped by `stop_kernel`; the session has none. The state is `none`. |
| `exited` | none | | The kernel ended by itself (a crash, the system out of memory, `exit()` in a cell); the session has none. The state is `none`. No event of that kernel follows. |
| `global` | | | An event with no cell or run to take it, such as the reply of `execute_silent`. |
| | `raw` | string | The backend's debug text of the event; not a stable format. |

#### `kernel_starting`

A kernel start that `open` carried has its kernelspec, and the kernel is about to be spawned.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `kernel_name` | string | The kernelspec that starts. |
| `display_name` | string | Its display name. |
| `language` | string | Its language. |
| `argv` | array | Its launch command (strings, with the `{connection_file}` placeholder). |

#### `kernel_start_done`

A kernel start that `open` carried ended: sent once for each such start, with what the `start_kernel` request would have answered. It comes before that kernel's `kernel_ready`.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `result` | map, optional | The start's result, as `start_kernel` gives it, when the kernel started. |
| `error` | string, optional | Why the start failed, as `start_kernel`'s error, when it did. |

#### `kernel_ready`

A kernel that a start (`start_kernel`, `restart_kernel` or an `open` with `start_kernel`) put in the session answered a `kernel_info_request`: it is idle and runs code sent from now on at once. Sent once for each kernel; none for one that exits before it answers or does not answer within 300 s.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `kernel_id` | string | The kernel's id, as the start's result gives it. |
| `idle_ms` | integer | Milliseconds from the kernel's spawn to its answer. |

#### `widget_event`

A change of a widget model, for the frontend's mirror of it. The binary buffers that belong to the event travel in `buffers` (msgpack binary, never base64). The events come in the order the changes happened, and each carries the whole of what it changes.

| field | type | meaning |
|---|---|---|
| `session_id` | string | The session. |
| `event` | map | A map with `kind` (see the table) and that kind's fields. |
| `buffers` | array | The binary buffers of the event (msgpack binary), one for each path of the event's `buffer_paths`. Empty for an event without any. |

| kind | field | type | meaning |
|---|---|---|---|
| `open` | | | A model came into being (the kernel opened a comm, or the same model reopened). |
| | `model_id` | string | The model's id. |
| | `model_name` | string | The model's name, such as `IntSliderModel`. |
| | `model_module` | string | The model's module. |
| | `model_module_version` | string | The module's version. |
| | `state` | map | The model's state. |
| | `buffer_paths` | array | One path into `state` for each buffer. |
| | `live` | boolean | True: a kernel owns the model. |
| `update` | | | A change of state, by the kernel, by a link or by an echo of the frontend's own change. |
| | `model_id` | string | The model's id. |
| | `state` | map | The keys that changed, with their new values. |
| | `buffer_paths` | array | One path into `state` for each buffer. |
| `custom` | | | A custom message from the kernel (a binary one arrives without its buffers). |
| | `model_id` | string | The model's id. |
| | `content` | any | The message body. |
| `close` | | | The kernel closed the model. |
| | `model_id` | string | The model's id. |
| `reset` | | | The kernel was stopped or replaced: every model is dead (its state stays) except those no code cell's view reaches, which are dropped. |
| | `pruned` | array | The ids (strings) of the models dropped, sorted. |
| `output` | | | Output captured by an Output widget, in the order it was captured. |
| | `model_id` | string | The Output widget's id. |
| | `event` | map | The captured event: `kind` is `stream`, `display_data`, `execute_result`, `error`, `clear_output` or `update_display_data`, with the fields those kinds have in a `cell_event`; `clear_first` (true) means the outputs were cleared first. |

#### `user_message`

A message for the user from the backend, such as the progress of installing ipykernel into an environment.

| field | type | meaning |
|---|---|---|
| `level` | string | `info`. |
| `text` | string | The message. |

#### `fs_event`

A change under a path watched with `fs_watch`. The kind is coarse: a frontend mostly needs to know that something changed.

| field | type | meaning |
|---|---|---|
| `watcher_id` | integer | The watch. |
| `kind` | string | `create`, `modify`, `remove` or `other`. |
| `paths` | array | The paths (strings) the event names. |

#### `proc_event`

Output or the end of a process started with `proc_spawn`. The `exit` is the last event of a process.

| field | type | meaning |
|---|---|---|
| `pid` | integer | The process, as `proc_spawn` named it. |
| `kind` | string | `stdout` or `exit`. |

| kind | field | type | meaning |
|---|---|---|---|
| `stdout` | | | Bytes from the process's terminal (its output and its error together), at most 8192 at a time. |
| | `data_b64` | string | The bytes, base64. |
| `exit` | | | The process ended. |
| | `code` | integer | The exit code (-1 when it is not known). |

#### `search_event`

Results of a `search_stream`: batches of matches, then one note with `done`.

| field | type | meaning |
|---|---|---|
| `sid` | integer | The search, as `search_stream` was given it. |
| `matches` | array, optional | A batch of matches: maps of `path`, `line`, `col` and `text`, as in the result of `search`. |
| `done` | boolean, optional | True in the last note of the search. |

#### `lsp_message`

A message from a language server started with `lsp_start`, or the end of the server.

| field | type | meaning |
|---|---|---|
| `lsp_id` | integer | The server. |
| `message` | map, optional | One JSON-RPC message of the server. |
| `exit` | boolean, optional | True in the last note of the server: its output closed. |
