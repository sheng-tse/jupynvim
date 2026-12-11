# Remote details

This is the reference behind [Remote notebooks](remote.md). Start there to set up a remote. Come here when a message is unclear or something needs fine control.

Words this page uses:

- The **remote** is the other computer, and `<alias>` is the short name you gave it. A **profile** is its entry in the `remote` option.
- The **backend** is `jupynvim-core`, the helper program that reads notebooks and talks to kernels. A **deploy** is jupynvim copying it to the remote.
- The **signed release** is the ready-made backend from the project's releases page. Its **signature** proves it is the file the project published, and [What jupynvim downloads](downloads.md) explains how that is checked.
- The **ssh master** is the one open SSH connection that everything shares, so that you log in only once.
- **Slurm** is a scheduler on many clusters. `srun` is its command that runs a program inside a job.
- The **message line** is where Neovim shows messages, at the bottom of the screen. A **notice** is a message from jupynvim, and **the log** is the file `lua.log` described in [Logs and other files](logs-and-files.md).

## Logging in

`:JupynvimConnect` opens a short-lived terminal split for the SSH handshake (password, 2FA) and sets up a ControlMaster socket, so it survives `nvim` restarts and later opens reuse it without re-authenticating. With no argument it shows a picker; a bare `user@host` (or any `~/.ssh/config` Host) connects ad hoc.

While the split is in terminal mode the message line shows `-- TERMINAL --` (with 'showmode', Neovim's default), so the split says what to do on its own top line, `jupynvim: authenticate <alias> here; press i if you clicked away` (on a narrow window `authenticate <alias> here; press i to type`), and the explorer, the backend update and their notices come once you have logged in. A failed login turns that line into `jupynvim: <alias> connect failed (code=N); :q closes this split`.

## What is copied to the remote

On connect, a Linux remote gets the backend that matches the plugin, uploaded to `core_path` when it is missing there or differs. By default that is the signed Linux release binary of the plugin's version for the remote's CPU (x86_64 or arm64). A remote other than Linux gets nothing uploaded: `jupynvim: <alias>: <os>: nothing uploaded; local_core uploads yours`. A backend you put at `core_path` there goes on running; with none there, the line then says `jupynvim: <alias>: <os>: no backend started; local_core uploads yours`.

The release is downloaded on this machine once per release, into `stdpath("cache")/jupynvim/release/<tag>/`, and its signature is checked here the way the installer checks one, when it is downloaded and again right before each upload. While that download runs (about 5 MB), the message line says `jupynvim: downloading the signed v<version> backend for <alias> ...`. It goes up over the connection that is already open, and the remote checks it once more before it replaces `core_path`: its SHA-256 must be the one checked here, and where the remote's own `ssh-keygen` can check signatures (OpenSSH 8.1 or newer) the signature is verified there too.

The notice says which, `jupynvim: backend v<version> updated on <alias> (signature checked)` or `jupynvim: backend v<version> updated on <alias> (checksum checked there)`. A remote that already has it gets nothing. Another release's folder in the cache is removed once it has gone unused for a day, so Neovims of different plugin versions that share the cache keep theirs.

### Uploading your own build

Your own build goes up only when the profile asks for it: `dev_core = true` uploads the cross build of this checkout (`:JupynvimCrossBuild`, redone on connect when the sources are newer; it needs zig and cargo-zigbuild 0.23 or newer), and `local_core = "<path>"` uploads the binary at that path, which must be one the remote can run; on a remote other than Linux, or a CPU with no release, it is the only way to have a backend uploaded. A plugin version with no release yet, such as a development checkout, says `jupynvim: <alias>: no signed v<version> backend for <arch>; dev_core uploads yours`. `:checkhealth jupynvim` lists what each profile uploads.

## With auto_install off

With `auto_install = false` a connect neither downloads nor uploads the release, not even one cached here, and says nothing of it (the log has a line). A backend already at `core_path` goes on running; with none there, the backend's start says `jupynvim: <alias>: auto_install is off; no backend started`, which on a narrow message line keeps the reason first, for example `jupynvim: <alias>: auto_install is off` or, narrower still, `jupynvim: auto_install off`.

With a `setup_cmd` or `slurm`, which can be what exits, the backend's exit is said with the reason while no backend has answered from that `core_path` since Neovim started or the last `:JupynvimDisconnect`: `jupynvim-core (<alias>) exited (code=N); auto_install is off`. Once one has, such an exit of a backend that was running (a job that has ended) is said alone, as `jupynvim-core (<alias>) exited (code=N)`, and a start that exits before it answers is said alone as a backend that did not start, `jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is gone`, or `jupynvim: <alias> did not start; :JupynvimConnect <alias>` where that does not fit the message line.

For an alias whose backend runs in a Slurm job, through `slurm` or `:JupynvimUseJob` (a login node with no `srun`, say), that line names a new job first: `jupynvim: the <alias> backend could not be started (code=N). :JupynvimUseJob <alias> <new jobid> if its job ended, :JupynvimConnect <alias> if the connection is gone`, or a shorter form down to `jupynvim: <alias> did not start; :JupynvimUseJob <alias> <new jobid>`. `dev_core` and `local_core` are a build you asked for, so they still go up.

With no ssh master (a key login before any `:JupynvimConnect <alias>`, or after the master has gone) no deploy runs: a remote with no backend says only that its backend could not be started (`jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is gone`), with `auto_install` on or off, and nothing is downloaded, uploaded or tried again until `:JupynvimConnect <alias>`.

## When the backend can't be copied

When the release cannot go up, the remote keeps what it had and the connect goes on with that. A remote with no backend yet then has none to start, until the release can go up or the profile sets `dev_core` or `local_core`.

For a profile with no `setup_cmd` or `slurm`, the notice takes the place of the backend's exit and adds `no backend started`, its cause first: where that does not fit the message line, the notice alone shows there (at 80 columns `jupynvim: <alias>: v<version> backend refused: bad signature`, at 50 `jupynvim: <alias>: backend refused`, or `jupynvim: backend refused` where the alias does not fit) and `:messages` has the whole line; with one, the exit is said and `:messages` keeps the notice; `auto_install = false` says no notice before it, so there the exit's line names it. A command that needed that backend, an open or a search, leaves the notice there and puts its own failure in the log.

### Why it was not copied

From a machine that cannot check signatures (no `ssh-keygen` of OpenSSH 8.1 or newer), or that has no `curl` while the release is not cached here yet, a remote gets a backend only from `dev_core` or `local_core`. The notice says why, for example `jupynvim: <alias>: v<version> backend refused: bad signature`, `jupynvim: <alias> refused the backend: <why>` when the remote's own check refuses it, `jupynvim: <alias>: backend not checked: ssh-keygen too old` when this machine cannot check signatures, `jupynvim: <alias>: curl not found; install it or set dev_core` when it has no `curl`, `jupynvim: <alias>: backend not checked: could not write temp files` when this machine's temp directory is full or not writable (a full tmpfs `/tmp` included), or `jupynvim: <alias>: could not store the backend download; see the log` when its disk is full. These last two are not remembered: the next connect after space is freed tries again.

### When a download fails

A release download that fails, `jupynvim: <alias>: backend download failed; set dev_core or local_core`, is not tried again for 60 s by a connect you did not ask for, the one that opening a remote file, a search or the explorer's first use makes while no backend is running for the alias, since a host that drops packets would hold the editor for about 46 s each time: such a connect says `jupynvim: <alias>: backend download failed; :JupynvimConnect retries` at once. Such a connect 60 s after the failure, over a live ssh master, tries the download again. While a backend is running for the alias, those actions use it and try nothing. `:JupynvimConnect` restarts the backend for the alias and tries the download at once, with no restart of Neovim; the kernels that backend runs end, also when the command has to log in again while that backend still runs on a connection of its own.

### When you interrupt it

A Ctrl-C during the deploy is not remembered: `jupynvim: <alias>: remote check interrupted; the next connect retries`, `jupynvim: <alias>: download interrupted; the next connect retries`, `jupynvim: <alias>: signature check interrupted; the next connect retries` or `jupynvim: <alias>: upload interrupted; the next connect retries`. While a failed download is held back for its 60 s, such a line ends `; :JupynvimConnect retries` instead: a connect you did not ask for would skip the download until then.

### Other cases

A remote that does not answer the deploy's first question, what it runs on, gets nothing and goes on with what it has: `jupynvim: <alias>: no OS or arch from the remote; backend not uploaded`.

So does one where the upload cannot be written beside a backend that can run, such as a shared install this user cannot write to: `jupynvim: <alias>: could not write to core_path; it keeps its backend`. That is said once in a Neovim for each alias, host and `core_path`, and a later connect puts the line in the log: for a directory that cannot be written it spends only the check, and for one that is full (a home over its quota, a full disk) it tries the upload again. Each connect looks again: once the directory can be written, the next `:JupynvimConnect` tries the upload again at once, with the explorer open or not.

A deploy that fails in a way none of these covers says `jupynvim: <alias>: the backend deploy failed; see the log`, and the connect goes on.

## How long a message stays

A warning or an error of a connect or a deploy stays on screen until you type a key, as does the line of a library download refused in the background (on its signature, or for a bad `JUPYNVIM_RELEASE_BASE`): each is held at the right edge of the row just above the message line, at any `cmdheight`, up to three of them with the newest at the bottom. A held line hides no later line, and none hides it: a command's own message, a mode message such as `-- INSERT --` and another plugin's echo keep the message line below it. A key typed within two seconds of the newest leaves it, so a key already on its way does not end it unseen; `:messages` has each once.

A notice longer than the message line shows a short form there: the first of its forms that fits, whole, never one cut short; where the alias does not fit (a 50 column window, a long profile name) the form leaves it out, for example `jupynvim: unsupported arch ppc64le`, `jupynvim: backend refused`, `jupynvim: now on job 34567890`. Its whole line is in `:messages`, right before the short one, and in the log; nothing waits for Enter. At `cmdheight` 0, where the next repaint wipes the message line, a progress or success line (`downloading ...`, `backend ... updated`) shows where a held line does, below any held ones, until the next notice or a key.

## The rules for core_path

`core_path` is the one remote path of the backend binary, never a command line. A bare name is found on the remote's `PATH` when the backend starts, so nothing can be uploaded for it: `jupynvim: <alias>: core_path is a bare name; backend not uploaded`. The deploy's probe hands it to the remote as one single-quoted word, whatever the login shell, and the remote's `/bin/sh` expands it once: a leading `~`, `~/` or `~user/`, environment variables such as `$HOME`, `$WORK` or `${SCRATCH}` (a shell variable set without `export` is empty there), and the POSIX parameter forms such as `${SCRATCH:-$HOME}`.

A `~` that an expansion leaves at the start is expanded as a login shell would: `${SCRATCH:-~}/bin` with no `SCRATCH` is `$HOME/bin`, `${SCRATCH:-~/s}` is `$HOME/s`, and a `~user` from an expansion is that user's home when the remote has such a user; any other is a path that does not resolve (below), and nothing of the value runs. The path it finds is what the deploy writes and the backend's start runs, so a `slurm` step on a compute node with another environment still runs the file the probe found. With no probe (`auto_install = false`), the backend's start has the remote's `/bin/sh` expand it the same way.

An environment or a wrapper goes in `setup_cmd` (shell setup run before the backend starts, such as `setup_cmd = "module load gcc"`) or `slurm` (a command the backend runs under, such as `srun ...`), not in `core_path`.

It may hold letters, digits, space, non-ASCII letters (accented, CJK) and `+ / = @ . _ : , ~ - # % ^ * ? [ ] { }`; a `$` must name a variable: `$NAME`, `${NAME}`, `${#NAME}`, or `${NAME:-word}` and the like, with any of the operators `:-` `-` `:=` `=` `:?` `?` `:+` `+` `##` `#` `%%` `%` and a word of these characters.

A quote, backslash, backtick, tab, newline or any of `! & ; | < > ( )` is refused by the deploy before it sends anything, with `jupynvim: <alias>: core_path has a character the remote shell cannot take` (the backend's start still runs it as written), a `~user` with no `/` after it (a home directory, not the backend's file) with `jupynvim: <alias>: core_path names a home directory, not a file`, and any other `$` (`$1`, `$$`, `$_`, `${1}`, a `$` at the end, an unclosed `${`) with `jupynvim: <alias>: core_path has a $ that names no variable`.

A variable's name ends where a name cannot go on, so what follows it is plain text (`$WORK[1]`, `$WORK:h`, and `$WORKé` is `${WORK}é`).

A `core_path` that does not expand there (`${SCRATCH:?}` with no `SCRATCH`) gets `jupynvim: <alias>: core_path does not resolve there; backend not uploaded`, and one whose expansion has a quote, backslash, `!`, backtick or control character, or is empty, gets `jupynvim: <alias>: core_path resolves to a path the remote shell cannot take`; nothing is uploaded for either. A `core_path` that is a directory on the remote is refused there, and nothing is moved into it.

## Opening a notebook

Opening a remote notebook never freezes the editor. Its buffer is on screen at once with one line saying what is being opened, the notebook fills it when the remote answers, and `<C-c>` in that buffer stops the open.

## Working on the remote

- **Files.** Remote paths use the `jupynvim://<alias>/<path>` URI scheme. `:JupynvimExplorer` opens a browser for the remote tree; while a session is active, `<leader>e` (the project root of the remote file you are in, found by walking up for a `.git`) and `<leader>E` (the remote working directory, which `:JupynvimRemoteCd` moves) mirror what those keys mean locally, and your file and grep pickers target the remote too. These keys are borrowed only for the length of the session: if you already had a mapping, jupynvim restores it exactly when the session ends, so your leader menu is untouched when you are not connected. Keys you had not mapped stay bound and fall back to the local equivalent.
- **Terminals, VSCode-style.** A bottom PTY shell (`:JupynvimTerm` or `<C-/>`) and a second one on the right (`<leader>tr`) tile together, so you can run a job in one and keep working in the other. Resize with Shift+hjkl in normal mode (or Ctrl+arrows, also in insert). Both run on the remote, with vi editing on the shell prompt.
- **Search.** `:JupynvimGrep <alias> <pattern> [<path>]` runs ripgrep on the remote and fills the quickfix list.
- **Slurm.** `:JupynvimUseJob <alias> [<jobid>]` routes the kernel through an `srun` overlay so it lands on an allocated compute node. The job id is what Slurm takes: digits, with an array task (`4096_7`) or a component (`4096+1`) after them. Anything else, such as the `<new jobid>` of a hint typed as written, is refused with a usage line and changes nothing.
- **Exits that say why.** When a remote backend ends, the message names what ended it. A signal is named (`SIGKILL`, `SIGTERM`, `SIGHUP`). When the whole ssh session is taken down at once (the host's out-of-memory killer, a kill of the session's process group, a dropped connection) ssh itself reports status 255, which says nothing about the cause, so the message first reads `session or connection lost` (`connection failed` when the backend never answered). The wrapper that starts the remote backend keeps a small record of its session in `~/.local/state/jupynvim/exits/` (under `$XDG_STATE_HOME` when that is set on the remote), which it removes when the session ends by itself. A record older than 7 days is swept when another session starts, unless its session still runs on that host. The next backend reads a record that is left over, and the message then names the signal (`SIGKILL`, or `out of memory (SIGKILL)` when the host's memory limit ended it). On a Slurm alias a step that ran out of memory (`srun` exits 253) is named `out of memory (SIGKILL)`. Any other exit status shows as `code=N`; a backend that did not start adds the last line it wrote to stderr, and every line a backend writes to stderr is in the Lua log. A `:w` of a remote file that fails because its backend ended or could not start says why as an error, which a `:silent w` mapping shows too, and the buffer stays modified.
- **Multiple remotes.** Local and several remotes coexist. Every notebook talks to its own backend: a local notebook always runs, saves and completes on the local one, even while a remote session is active, and a remote notebook on its remote. `:JupynvimUseLocal` points the explorer, terminal and picker keys back at this machine without stopping any backend. A remote file is one buffer whichever of these names you use: `~/work/train.ipynb`, a relative name and the absolute path the explorer shows are the same notebook, and opening it again focuses the one that is open. A path through a symlinked directory or with a `..` step is a different name, and opens a second buffer. A notebook is open from one backend at a time: opening the same path from another remote, or locally, is refused until the first is closed with `:bwipeout`, and `:edit` of that path goes to the notebook already open. `:bdelete` only hides the buffer, which keeps its backend: `:edit` of the path (or `:buffer`) brings the remote notebook back and says so. After `:bwipeout`, `:edit`, a file explorer and `:JupynvimOpen` open the path from this machine.

## Neovim on the server: ssh, tmux and mosh

The [workspace above](#working-on-the-remote) keeps the editor on your machine. You can also run Neovim itself on a server, in a terminal that is ssh'd in, and open notebooks there with the plugin installed on the server. Nothing is set up for it. Some words are explained in [Image details](image-details.md).

- **Over ssh.** The terminal on your desk cannot open the server's memory or files, so the first two questions of [How an image reaches the terminal](image-details.md#how-an-image-reaches-the-terminal) are refused and the third is confirmed: every picture goes through the connection once, compressed with zlib, in paced pieces that leave typing alone. Scrolling, folding and window splits send no image data, and only a block whose picture changed is sent again. Neovim on your machine with its backend on the server (the [profiles](remote.md#set-it-up)) draws with shared memory, as it does locally, and only the notebook's own output data crosses the link, once.
- **In tmux.** The picture's escapes are wrapped for tmux and passed through to the terminal; the picture's cells are plain text to tmux, so splits and redraws keep working, and a terminal that attaches later (a detach and an attach) is sent the pictures that are on its screen. tmux needs `allow-passthrough on` (see [Images](images.md#in-tmux)); with it off, jupynvim says so once in a line that names the setting and shows the pictures as text until it is on.
- **Under mosh.** mosh does not carry Kitty graphics, and no question is answered, so after 1.5 seconds jupynvim chooses text mode by itself: every picture is half blocks in the terminal's colours, nothing else is written to the terminal for a picture, and the rest of the editor works the same.
