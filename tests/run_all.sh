#!/usr/bin/env bash
# Comprehensive test runner for jupynvim.
#
# Runs:
#   0. isolation_audit.py (static: no fixed temp path, no blanket kill, tmux
#      only on a private server, every test on the run env and wired in here)
#      + gitignore_spec.sh (the fake library sources are tracked, while the
#      top-level examples/ playground and the build output stay ignored)
#      + ci_spec.py (the CI workflow, its kernel environment and provisioning, the log check: what .github/workflows/ci.yml promises)
#      + audit_rules_spec.sh (the audit's rules for the node helpers under
#      tests/ and the native library's Rust files, on made-up trees)
#      + layout_audit.py (nothing loose outside the allowlist; tests/README.md)
#      + module_names_audit.py (no name of the plugin's module table is defined in two files)
#      + image_docs_audit.py (each image option, command and claim of the
#      README against the code it describes; no tool the pipeline replaced
#      is named but by the old name of the text renderer and the proofs)
#      + shell_portability_audit.py (every shell script parses with bash 3.2
#      and its sh scripts with dash, where the machine has them; no plain
#      ${a[@]} or ${a[*]}, which set -u in a bash before 4.4 calls unbound
#      for an empty array: the guarded ${a[@]+"${a[@]}"} instead)
#   1. cargo test (Rust unit tests; the web engine's are in step 1b), then
#      cargo build --release. On a runner (JNV_SUITE_RERUN=1) through
#      tests/lib/suite/cargo_rerun.py: every test executable runs
#      (--no-fail-fast), and a failed one's failed tests run once more alone
#      (--test-threads=1), which decides: "FLAKY: cargo test BINARY TEST
#      failed beside other tests and passed alone" in its output and the
#      summary, or "FAIL: ..."
#      + the fake libraries the native tests load (cargo build --release --examples)
#      + mathgrammar_spec.sh (the library's math grammar against its reference
#      implementation in node: the committed goldens, and a fresh random
#      corpus each run)
#   1b. web_engines.sh --cases, then --timing: the web engine's suites, a
#      process per case, right after the build while nothing else runs, as
#      they measure wall clock and idle CPU. On a runner (JNV_SUITE_RERUN=1)
#      a failed case runs once more alone after the rest, which decides
#      (its FLAKY or FAIL line in the summary, as for cargo test)
#   2. backend_integration.py (Python harness against jupynvim-core)
#      + widget_protocol.py (the ipywidgets comm protocol on a real kernel:
#      widget state, callbacks, progress bars, Output widgets, binary buffers,
#      restarts)
#      + stream_batches.py (stream text in 16 ms batches that keep the order
#      of the kernel's outputs, and a kernel that exits while the backend is
#      slow: everything it wrote arrives before the exit is reported)
#      + kernel_stall.py (a kernel that stops reading its shell socket, as
#      ipykernel 7 sometimes does, is nudged over a connection of its own: the
#      cell it holds goes idle, a busy or healthy kernel is never nudged)
#      + connfiles_spec.py (kernel connection files: a private runtime dir,
#      0600 files in 0700 dirs, removed when a kernel stops and when its
#      backend exits or is killed, swept at the next start, ports bound by
#      the kernel)
#      + reserved_execute_e2e.py (a second cell run the moment the first one's
#      output arrives is never lost: 40 pairs of cells on ipykernel with
#      reserved ports, each pair on a new backend and kernel)
#      + isolation_spec.sh (the run env at run time: its dirs, nvim's paths,
#      a private tmux server, the process finder, the backend and the kernel)
#      + spec_out_spec.sh (what spec_out below prints and keeps of a
#      headless spec's output, so a failed spec names its failing checks)
#      + runner_rule_spec.sh (the runner rule of a measurement in Lua, Python
#      and the shell: on a GitHub runner a figure within 3 times its limit is
#      reported and passes, beyond it fails; anywhere else over it fails)
#      + release_sign_spec.sh (the release job's signing script, run with a
#      throwaway key)
#      + timed_beside_spec.sh (the timed checks of the stream tests beside
#      other sections: a run over its limit is not judged there but writes
#      one line to JNV_SECTION_QUIET and ends 0, so the suite runs it again
#      alone)
#      + image_beside_spec.sh (the timed checks of the image specs beside other
#      sections: a check over its limit there is not judged but written to
#      JNV_SECTION_QUIET with the check's name, and the suite runs that spec
#      again alone, where the same limit decides; image_measure.sh asks for its
#      alone run at once; with no JNV_SECTION_QUIET every check is judged)
#      + sections_spec.sh (this runner: every section a run of its own,
#      several at a time, each printed whole and in order, a leftover check
#      per run, a clean stop on a signal, the case blocks of a split section)
#      + web_engines_spec.sh (what web_engines.sh schedules and reports, on
#      stub executables)
#   3. lua_e2e.lua (headless Neovim Lua tests)
#      + redraw_rate.py (a stream burst on a real editor with a UI attached: a
#      progress bar rewritten 1000 times a second and 100,000 flushed prints draw
#      at most 32 frames and 32 UI flushes in any second, the event loop is late
#      by under 33 ms at p99 and 100 ms at most, and what is drawn after idle is
#      what a fresh open of the saved notebook shows)
#   4. cellui_spec.lua (also the queued cells of a run and the release when
#      a backend exits) + markdown_spec.lua + remote_hl_spec.lua (headless
#      render/UI specs) + remote_pick_open_spec.lua + remote_open_layout_spec.lua
#      (window placement when opening a file from the remote explorer/picker)
#      + remote_async_open_spec.lua (a remote open never waits: the
#      notebook's own buffer shows what is being opened at once and the
#      backend's answer fills it; <C-c> stops it)
#      + dispatch_keys_spec.lua (global keys are session-only, issue #24)
#      + deploy_probe_spec.lua (ssh round trips spent verifying the
#      remote backend binary; each one costs 20-50s on a loaded cluster)
#      + keymap_override_spec.lua (override modes, issue #30; a bad override
#      must not break the open; the user's keys with the defaults off, #53)
#      + image_b64_spec.lua (whitespace in image base64, and what a render
#      may cost once an image is transmitted)
#      + image_model_spec.lua (the editor's model of image values: the bytes
#      the backend sends kept byte for byte, one list of image types, base64
#      made in one place, every place the transport converts given back as
#      the file has it, and the files :JupynvimSaveImage writes)
#      + image_pipeline_spec.lua (the image pipeline on the real library: the
#      size of an image, the medium, lazy loading, the terminal's storage,
#      held writes, shared-memory names, the cell's pixels, the display scale
#      and the colour scheme of an SVG, on a simulated terminal)
#      + image_term_spec.lua (the terminal's identity: the kitty markers, one
#      row for every other terminal the environment names, GNU screen, the
#      names an XTVERSION answer and a tmux client give)
#      + image_tmux_spec.lua (tmux and the pictures, against a scripted tmux:
#      the state it prints, what hides a pane, the hooks added, kept and
#      removed, at most five queries a second, what a change does, and the
#      writes held while the pane is hidden)
#      + image_anim_spec.lua (a GIF, an APNG or an animated WebP: every distinct
#      frame uploaded once and shown by one highlight change, the clock, the
#      names of the groups, the storage cap, replace mode, tmux, writes held,
#      on a simulated terminal)
#      + image_open_spec.lua (the open of a notebook heavy with images: one
#      sync_view for the probes of a render, no second render for answers
#      the request gave, views asked only near the windows, a cell's gone
#      outputs cleared without a walk of every key)
#      + image_lazy_spec.lua (the open's stand-ins: every image laid out by
#      the first render with no wait for the library or the scale, its bytes
#      fetched only near a window or for a command, one request in flight a
#      backend, the remembered cell and scale, BufReadCmd's line count in C)
#      + reopen_lsp_spec.lua (which language servers attach, issue #32)
#      + bridge_text_spec.lua (the code view and the text sync of a language
#      server without notebook support: didOpen, didChange in both sync kinds,
#      foreign clients, the diagnostics the code view makes up, budgets,
#      Neovim 0.11's notify without a buffer number, and the .jl name a
#      Julia server reads with every name translated back)
#      + bridge_notebook_spec.lua (a server with notebook support is told the
#      notebook as cell documents, and its diagnostics come back on the
#      buffer's rows)
#      + kernel_wait_spec.lua (hover and completion on a notebook come at the
#      language server's time while its kernel runs: with real kernels, the
#      kernel client answers at once while a cell runs or waits and the
#      backend does while a run no cell shows is in flight, in text and
#      notebook mode, in both cell modes, on a remote notebook, with no kernel
#      and while one starts; with the kernel idle its answer joins, also once
#      a cell deleted while it ran or waited is gone, and after a restart;
#      budget B22)
#      + kernel_cursor_spec.lua (the cursor position the kernel's client sends
#      with completion and hover is in code points, not bytes: a multibyte row
#      above the cursor, a character outside the BMP, a character past the row's
#      end, and a cell that is not the buffer's first rows)
#      + translate_spec.lua (requests and edits across cells in notebook mode:
#      hover, completion, locations, rename, code actions, symbols, semantic
#      tokens, inlay hints and the server's applyEdit and showDocument, each
#      with cell positions to the server and buffer rows to Neovim)
#      + edit_spec.lua (an edit a language server makes to a notebook in cell
#      command mode: rename, the code action menu, a server's applyEdit,
#      formatting, willSaveWaitUntil, an edit made from another window, in text
#      and notebook mode, and real ty, ruff and pylsp when
#      JUPYNVIM_TEST_LSP_ENV names their folder)
#      + save_spec.lua (:w of a notebook runs the save events a file write runs:
#      BufWritePre before the buffer is read and BufWritePost after a save that
#      worked, for :w, :update, :wall, :wqa, :x, :wq and :xall of a local
#      notebook, a notebook on a remote and a jupynvim:// file, none after a
#      failed save; Neovim's willSave, willSaveWaitUntil and didSave, and the
#      notebook protocol's didSave; a BufWritePre autocmd that calls
#      vim.lsp.buf.format(), in notebook mode one request for each code cell;
#      conform.nvim (a stand-in) driven LazyVim's way, with every lsp_format, and
#      its own format_on_save and format_after_save, always on the code view
#      and never on a markdown, separator or output row; a hook that errors, a
#      hook that writes again; the hooks that make the folder of a file on save
#      (the one-line snippet, vim-mkdir, LazyVim's auto_create_dir, AstroNvim's
#      create_dir) on the save of a notebook on a remote or a jupynvim:// file:
#      its events name it by its address, no folder is made here, no error is
#      said, every language server URI stays the file URI; what a save hook
#      changes in a notebook: the source rows of code cells only (a trailing-whitespace strip, setline and
#      nvim_buf_set_lines, normal! gg=G, retab, a hook that removes the
#      trailing blank rows, in cell edit and command mode, undone in one step,
#      on a notebook on a remote, a jupynvim:// file left as it is); the cost of
#      the events and of that guard; every case in a Neovim of its own with a
#      real save command; and real ruff and pylsp when JUPYNVIM_TEST_LSP_ENV
#      names their folder)
#      + save_plugins_spec.lua (the formatter plugins that read a whole buffer
#      format a notebook's code cells: formatter.nvim, neoformat and ALE, the
#      real plugins at their pinned commits with black and R's styler, set up as
#      their READMEs say, on :w and by hand, in cell edit and command mode;
#      lazy.nvim loading formatter.nvim on its command stub; a .py file of the
#      code view as the control; outputs arriving while a formatter runs; the
#      cost of the adapters. They need JUPYNVIM_TEST_LSP_ENV with the plugins
#      provisioned: with it unset one SKIP line is printed and only the two
#      timed checks run, on stand-ins)
#      + answers_spec.lua (what a language server names in an answer lands on
#      the notebook's rows from any request: cells named by a notebook-mode
#      server asked about a .py file, a text-mode server's reading of the file
#      on disk, a notebook that is not open, the server's own applyEdit and
#      showDocument, a rename that changes every occurrence the server
#      resolves to the declaration, and the R languageserver shown the
#      notebook as <notebook>.ipynb.R with a twin under its own name, also when
#      it answers every place under both names (each place once: locations,
#      edits, symbols, call hierarchy, the server's own applyEdit; fake
#      servers only)
#      + answers_real_spec.lua, once for each group of servers (the real ty,
#      basedpyright, pyright, pylsp and julials, and the real R server with
#      languageserver 0.3.20 and with 0.3.18, asked from a file next to the
#      notebook and from the notebook: references, definition, rename,
#      symbols, call hierarchy and the answers that name no place twice, from
#      the notebook's own bridged client; with JUPYNVIM_TEST_LSP_ENV unset, or
#      a server missing there, that server prints SKIP and nothing else fails)
#      + resolve_spec.lua, once for each half (text mode, notebook mode): a
#      code action picked from its menu and a completion item sent back to
#      their resolve request carry the rows of the answer they came in,
#      after output rows moved the cells (a server that refuses an item it
#      did not make, as ruff does)
#      + env_spec.lua (the kernel's environment reaches every language
#      server of a local notebook: the interpreter in the keys each Python
#      server reads, the project, workspace folders and JULIA_LOAD_PATH of a
#      Julia server, the libraries of an R server (its own first, the kernel's
#      after, from the same R only), asked without blocking from
#      the kernelspec and the kernel's own Julia or R, a restart when the
#      kernel changes it, a probe that fails or runs too long, a remote
#      notebook, the budget of the open path, and that no start of a kernel
#      (the open's, the start and restart keys, the API, the kernel picker, a
#      recovery's) runs a process on the main loop and tells the language
#      layer once; stand-in servers in processes of their own and the real
#      Julia and R probes when present)
#      + attach_spec.lua (a notebook gets every server the user's
#      configuration names, at the open or as soon as a config appears, and
#      nothing polls: vim.lsp.enable at the open and after it, nvim-lspconfig's
#      legacy setup() before the open and run by lazy.nvim inside the attach,
#      mason-lspconfig's batch of enables, lsp_blocklist on every path, a
#      remote notebook, no config at all; stand-in servers in processes of
#      their own behind a model of the legacy framework)
#      + root_spec.lua (a notebook's language server starts in the notebook's
#      own project, whatever Neovim's working directory is: root_markers plain
#      and nested, the lspconfig r_language_server function form, a string or
#      a function root_dir, the folder when no marker is found, the server's
#      working folder, a remote notebook's root found on its remote, clients
#      shared within one root, the lookup budget; stand-in servers in
#      processes of their own)
#      + lsp_servers_spec.sh (the seven real language servers on a notebook:
#      pyright, basedpyright, pylsp, ruff, ty, julials and r_language_server,
#      each through the matrix of checks C1 to C11 of tests/lib/lsp/matrix.lua
#      in a Neovim of its own, strict; julials once more with the notebook
#      outside the kernel's project; and the guard that TEXT_MODE and
#      NO_CELL_PULL are what probes of the pinned versions give. It needs
#      JUPYNVIM_TEST_LSP_ENV, the folder tests/lib/lsp/provision.sh made: with
#      it unset, or a server missing there, that server prints SKIP and nothing
#      else fails; its wall time is printed against its budget)
#      + edit_nav_spec.lua (moving between cells while editing, issue #27,
#      and which cell an output row belongs to)
#      + vkitty_spec.py (the headless Kitty graphics harness on synthetic
#      streams: the tokenizer, Unicode widths, the VT emulator, Kitty graphics
#      and media, placements and animation, the renderer and SSIM, the relay,
#      the faults and the throughput groups, and the file checks of meta)
#      + multi_image_spec.lua (several images in one cell, issue #34, and
#      clear_output(wait) / update_display_data)
#      + cellbox_spec.lua (the cell box: images placed from the rows recorded
#      under the last line, the blank row under it as the statuscolumn sees it,
#      the right border's marks row by row, what a redraw keeps of them, and
#      the timing of both)
#      + diag_rows_spec.lua (diagnostics shown as rows, inside their cell's
#      frame, and the FileType handlers of plugins that load after the
#      notebook opened)
#      + install_spec.lua (installing the binary without lazy.nvim, #33)
#      + output_cache_spec.lua (equal-length output after fast reruns)
#      + html_table_spec.lua (a Styler-like output shows its HTML table as text)
#      + stale_output_e2e.lua (redefine a function and rerun its unchanged caller)
#      + output_view_spec.lua (outputs cut, expanded, hidden or given a number
#      of lines, #37)
#      + config_comment_spec.lua (the image size the comment above image_rows
#      and the README example state is the default the code has, #46)
#      + pixi_env_spec.lua (the frontend's walk for a project python: venvs,
#      then Pixi's default env, python.exe at its root on Windows, #47)
#      + backend_startup_spec.lua (a second notebook opening while the first
#      one's backend is being attached joins it: one spawn, local and remote, #44)
#      + rpc_reader_spec.lua (the backend's stream cut into frames by the Lua
#      reader and by the library's, whatever the chunking, the switch between
#      them with bytes pending, and the budgets B3 and B3b)
#      + rpc_garbage_spec.lua (the garbage one 5 MB image frame leaves in each
#      reader: bytes allocated at most 3x the frame, and the collector debt
#      the calls after it pay at most 0.5 ms)
#      + kernel_start_spec.lua (a kernel start ended by closing or reloading its
#      notebook, or replaced by a newer start, a restart or the picker's choice,
#      is not shown as an error and leaves the newest start's state)
#      + kernel_choice_spec.lua (a kernelspec whose interpreter cannot be
#      found: the picker marks it and refuses it, the start errors are one
#      line with the way out, the picker is offered once with a UI, the
#      started notice names a replaced spec)
#      + rpc_blocking_spec.lua (a request answered without the event loop:
#      call_blocking's reads, timeouts, late answers, exit and fallbacks
#      against the stand-in backend tests/lib/backend/slow_core.py)
#      + probes_spec.lua (the probe cache: the interpreter's site-packages
#      directories and the core's version are asked of a process once, then
#      read from a file until what they came from changes)
#      + fast_open_spec.lua (the open path of a local notebook: nothing waits
#      between the read and the return of the open, the first frame goes out
#      before the language servers and the kernel's start, the kernel is
#      started by the open itself and its readiness is told)
#      + first_frame_spec.lua (every paint from an open on shows the framed
#        notebook, never the rows with no frames: :e, :e!, :tabe, a reopen with
#        its undo file and cursor sidecar, images as text, a remote open, a
#        FileType handler that redraws and the pictures sent while it renders,
#        read from a decoration provider in a
#        child Neovim whose main loop paints; no paint shows the read's
#        stand-in, whichever way the read comes (typed, a mapping, a picker's
#        insert-mode command, a remote :e!, a jupynvim:// URI, a new notebook,
#        :bdelete then :buffer); Render.render_now drops a refresh
#        scheduled before it; Esc from edit mode still paints)
#      + run_while_starting_spec.lua (a run asked for while the kernel starts,
#      by the open, a start by request, a restart or the kernel picker, waits
#      shown queued and goes to the kernel in order once it is up; a failed
#      start, a stop, a restart, a death and a closed notebook release it
#      with no message of their own)
#      + release_version_spec.lua (pre-release versions such as v0.5.0-beta.1
#      through every reader of a version: the installer and its downloads of
#      the core, the library and the web helper, the binary, library and
#      helper checks, :checkhealth, the deploy check, the kernel language
#      server, the release workflow's tag check, and one version in every
#      manifest of this tree and its Cargo.lock)
#      + native_spec.lua (the in-process library libjupynvim from Lua: its
#      discovery and checks, jobs, the pump, the budgets of what each may cost
#      the UI thread, shutdown and the path without it)
#      + widget_spec.lua (the widget mirror: saved state, events, outputs of
#      an Output widget, and a widget's redraw that keeps the buffer clean)
#      + widget_e2e.lua (the widget protocol on a real kernel: tqdm bars live
#      to 100% within 320 ms of their event, a slider's change before the
#      kernel's reply and the kernel's view of it, a button click, a live
#      Output widget's image given back as the file's text, and the saved
#      state back with no kernel)
#      + palette_spec.lua (the palette tokens derived through the library from
#      highlight groups, the overrides, the highlight groups and event,
#      readable(), the path without the library, its budgets)
#      + routing_spec.lua (a local and a remote notebook open at once: every
#      request goes to the notebook's own backend)
#      + stream_writer_spec.lua (Kitty graphics written through nvim_ui_send,
#      nothing sent for a gif out of view or a render that changed nothing)
#      + lib/stream/escape_scan.py --self-test (the scanner of cut escape sequences
#      the stream screen tests use, on streams with known answers)
#      + stream_palette_spec.lua (the palette's background question behind
#      gif frames in flight: their status answers are not taken for its own;
#      asked with `always`, a marker fences it with nothing in flight too, on
#      Neovim 0.11 as well, and an upload's segments in flight are counted)
#      + outtext_spec.lua (output text: the rows of an output with escape
#      sequences and carriage returns resolved, through the library and the
#      Lua builder, which must agree on a corpus of kernel captures, on random
#      input and on every escape followed by one or two bytes)
#      + stream_text_spec.lua (stream outputs on stores of the library: the
#      rows, colors and marks of a stream that grows by appends equal the
#      window over its joined text, for a cell and an Output widget, and a 50
#      MB stream grows by 4 KiB appends in under 2 ms a frame, its carry read
#      once)
#      + frame_clock_spec.lua (the frame clock of a notebook buffer: at most one
#      frame per 33 ms, the first after a quiet spell on the next tick, the last
#      request always served; each member of the rule, the order of a frame's
#      steps and how requests merge)
#      + ansi_spec.lua (ANSI colors in outputs: the highlight groups of a
#      style and their caps, the 16 colors from the user, the terminal's
#      OSC 4 answers, the colorscheme and VS Code's defaults, :checkhealth)
#      + signing_spec.lua (release signatures: the verifier, the self-test, the allowed signers rules)
#      + deploy_sign_spec.lua (the remote deploy: the signed release, checked here and on the remote, and your own build only by opt-in)
#      + explorer_list_spec.lua (the remote explorer's first listing: its
#      guard times the backend's answer, not the deploy before it, and a
#      listing that failed is asked again by the next open, in the buffer
#      explorer and the snacks picker one)
#      + log_spec.lua (lua.log and core.log stay within their cap: the
#      rotation that keeps the newest lines, long lines cut, two writers,
#      and a log path that is not a regular file)
#      The restart specs below start real backends and kernels, so they run
#      apart from the specs above: restart_spec, restart_guard_spec and
#      restart_guard2_spec run in parts (tests/lib/restart/restart_parts.sh
#      keeps each one's boundary words), every part a section of its own with
#      the whole hang guard, a line of its cases, time and load, and the
#      cases it ran against the cases it lists, then one section per spec
#      that checks its parts' lists take every case it lists once;
#      restore_model_spec, rpc_recover_spec and write_chain_spec run whole.
#      + restart_parts_spec.sh (the parts take every case of their spec once,
#      in order, a boundary word no case has fails its part, a part runs only
#      its own cases and JNV_RESTART_CASES picks among them, every restart spec
#      says each case's time and its part line, a case of restart_spec that
#      raises fails and the next one starts clean (I3's one-round cases too),
#      this file's table has one section per part of every restart spec and
#      one count section per spec in parts, and their commands give every
#      part its words, its label and its own count, and the count section
#      the parts' lists)
#      + restore_model_spec.lua (the notebook model a restore sends, the Lua
#      writer's bytes against the backend's, serde_json's float text for 15,000
#      numbers, the numbers Neovim's msgpack encoder gets wrong, the file's own
#      form kept for what a restore did not change (also over a file without
#      cell ids or with a repeated one, after cells were inserted, deleted,
#      moved or given another type, the pairing of cells and a file's empty
#      lists), the reader of the file and its
#      budget, a pipe at the notebook's path that must not block :w, and the
#      time budgets)
#      + stand_in_spec.lua (the image members an open left in the backend,
#      read back from the file after a crash: the editor's xxh3 sum equals
#      the backend's for every fixture image and the texts around its edges,
#      with and without the bit library; the editor's writer resolves them
#      as the backend's restore does, over a file as opened, one saved with
#      a cell inserted and no ids, one that lost a member and a pasted cell;
#      the lines of the images left out at 40, 80 and 200 cells)
#      + rpc_recover_spec.lua (the RPC client's exit reason and signal, the
#      calls pending at an exit and their dispositions, holds, restores,
#      successors, the stub, the backend_info frame, the held calls a client
#      leaves when it dies, a call made in the turn of an exit, call_now and
#      the redirect, a session held twice, a dead client's session ids, and a
#      later restore after a failed one)
#      + restart_spec.lua (backend restart recovery: the backend is killed or
#      stopped, a new one starts at once, the notebooks are restored from the
#      editor's copy with their kernels, one notice each, :w through the new
#      backend, a call in flight sent again, a crash while the kernel starts,
#      an explicit kernelspec, a call during the respawn, a 5 MB notebook,
#      the file's form after a recovery, also for a notebook without cell ids
#      whose cells were moved, each signal named in the notice and the logs,
#      the restore payload, one restore per notebook, and Neovim leaving)
#      + restart_guard_spec.lua and restart_guard2_spec.lua (when the backend
#      cannot come back; both build on tests/lib/restart/restart_guard.lua:
#      the crash-loop guard, a backend
#      that does not start, a disconnect and the calls made or in flight
#      then, a restore the backend refuses, :JupynvimRecover, also one that
#      fails again and a run made in its turn, and :w written from the
#      editor's copy (the file's form kept for what did not change, also for
#      a notebook without cell ids whose cells were moved, for cells given
#      another type, and for a notebook whose cells repeat an id), a remote
#      notebook's as a local recovery copy (private, with a name no other
#      notebook shares), a remote alias whose connection is gone and
#      :JupynvimConnect, a notice that cannot be drawn, a Slurm job that
#      ended, and every action on a blocked notebook; a remote :w with only
#      the backend gone, written over one ssh channel, and :JupynvimUseJob
#      taking only a Slurm job id)
#      + write_chain_spec.lua (a failed write of a notebook or of a jupynvim://
#      file stops the rest of the typed line or mapping, as a failed write of a
#      plain file does, and never stops the writes of the other buffers of a
#      write-all; a write that no typed line or key drives, an autosave on
#      another event or a timer, and a write during startup interrupt nothing;
#      it runs itself again in an editor that has entered, nvim -l)
#      + remote container case parses (tests/container/remote/remote_container.sh
#      and its spec tests/spec/remote/remote_container_spec.lua need a docker
#      daemon and a backend cross-built for Linux, so they are a release check
#      and no section; this section only keeps the two files parsing)
#      + remote matrix spec (tests/container/remote/remote_matrix.sh, the matrix of
#      the plugin over ssh, in tmux and under mosh, is a release check for the same
#      reason; tests/spec/remote/remote_matrix_spec.py keeps what needs no container
#      true: its case list and its exit without docker, tests/lib/remote/ssh_tee.py,
#      and every check of tests/lib/remote/matrix_check.py (the RPC, the answers to
#      the questions, the rows of the pictures, the decision time, the screen against
#      another screen) on streams and recordings it makes, each passing a right input
#      and failing a wrong one)
#      + api_spec.lua (the kernel API, jupynvim.api: kernels of its own from a
#      plain script buffer on a real python3 kernel, the exported names against
#      docs/api.md, every way a run ends, the backend's hello, the budgets)
#      + api_notebook_spec.lua (the kernel API and notebooks: a notebook's own
#      kernel through the API by buffer, path and reuse, shared with its
#      cells; every way the notebook's kernel changes reaches its handle once
#      and in order; a start during the open's own start sends one request;
#      a remote notebook and script kernel stay on their backend)
#      + api_recipe_spec.lua (the script recipe of docs/scripts.md run as it
#      stands: send-line, send-selection and send-cell on a real python3
#      kernel, a .jl buffer on a Julia-language kernel, a notebook's kernel
#      shared with a script; no REPL, no extmark, no drawing call in a
#      script; no selection inside a notebook cell is sent)
#      + api_queue_spec.lua (one run at a time per kernel: runs issued at once,
#      from the previous run's output or during a run reach a kernel that
#      records its requests one after the other, with cells, API runs, a
#      remote backend and real Python kernels; a completion is not held;
#      an interrupt, a restart, a death and a shutdown end the waiting runs)
#      + jitguard_spec.lua (the LuaJIT machine-code guard: the decision on
#      synthetic trace events, its K against healthy processes, a process
#      starved of machine code put through a storm and through cellops_spec,
#      :checkhealth)
#      + lazyvim_fixture_spec.lua (the pinned LazyVim fixture's files read as
#      Neovim runs them, with no plugin installed and no network: init.lua's
#      clone of lazy.nvim at its pin and the error of an unbootstrapped data
#      dir, the options lazy.setup gets, the plugin specs, the measurement
#      hooks and the two json files)
#      + lazyvim_bootstrap_spec.sh (the fixture's bootstrap, jnv_lazyvim_home,
#      with a stand-in nvim: its two steps and their env, the hash, the pin,
#      lockfile and tool checks, the stale and the concurrent lock, a step
#      that fails, hangs or is stopped, a second call that starts nothing)
#      + web_spec.lua (the offscreen web engine from Lua on the real helper
#      and its test engine: renders, the frame cache, live views, crash
#      recovery, the config, the one notice, :JupynvimWeb, :checkhealth,
#      the frames of a whole batch fetched before its callbacks, and what
#      each may cost the UI thread)
#   5. frame_layout.sh (real rendered screen via tmux: frame alignment across
#      terminal-split / floating-window layout changes)
#      cellbox_screen.sh (real nvim via tmux: the first cell's top border on
#      open and after a cell is added, the blank row under a cell's last line
#      with its borders and the selected cell's bar, the blank row before the
#      first output, and the right border: skipped only where it would cover
#      text, its color, and what it costs a keystroke and a scroll)
#      diag_rows_screen.sh (real nvim via tmux: diagnostics shown as rows leave
#      no hole in a cell's frame, through a resize, an edit and scrolling, and
#      Markdown is not painted as Python when LazyVim starts on a notebook)
#      vkitty_screen.sh (the headless Kitty graphics harness against tmux 3.5a:
#      the VT battery, every stream's screen and cursor compared with the
#      emulator's)
#      remote_hl_screen.sh (real rendered screen via tmux: dashboard/explorer
#      highlights actually paint)
#      edit_nav_screen.sh (real nvim via tmux: ]c/[c while editing a cell)
#      boundary_screen.sh (real nvim via tmux: edits that would break a cell
#      boundary, and what :w saves)
#      undo_screen.sh (real nvim via tmux: undo and redo around outputs, cell
#      moves and the history an open reads back)
#      output_view_screen.sh (real nvim via tmux: <leader>no, <leader>nO and
#      <leader>nl, :q after them, and u after a restart with an output
#      expanded or hidden)
#      styler_screen.sh (real nvim via tmux: a pandas Styler, live from a
#      kernel and saved in the notebook, shows its table as aligned text and
#      never its repr, a 600-row table is cut by the output cap, a named
#      index keeps its column labels right-aligned and "<" text reads as written)
#      queued_screen.sh (real nvim via tmux, read with its colors: Run all
#      marks the cells waiting behind the running one "[*]" with a dot of the
#      header color and a calm frame; a restart and a backend killed with
#      kill -9 give them the badges they had, and stop the running cell's time)
#      first_frame_screen.sh (real nvim via tmux behind the Kitty harness's
#      relay, which records the bytes it writes; the screen after each
#      synchronized update is judged by lib/open/first_frame.py: :e, nvim with
#      the notebook, :e with the pinned LazyVim fixture and :e! never show a
#      frame with the first code cell and no box above it, or the first
#      markdown cell as typed, and none shows the read's stand-in (--no-stand-in);
#      :e! goes from the old framed notebook straight to the new one
#      (--all-framed); JNV_FIRSTFRAME_EXTRA=1 adds nvim -S of a
#      session and the :e after it, :sp and a LazyVim launch)
#      run_while_starting_screen.sh (real nvim via tmux: <C-CR> right after :e,
#      while the kernel boots, shows the cell queued before its output, says
#      nothing, and the output follows once the kernel is up)
#      fast_open_screen.sh (real nvim via tmux, the reference notebook in a
#      minimal config and in the pinned LazyVim fixture, `:e` and a launch:
#      10 runs after a warm-up each, the medians of the first framed screen
#      under 200 ms and of the kernel's readiness under 600 ms, a clean run
#      over 250 ms or 800 ms failing, and on every run the structural checks:
#      nothing of the plugin waits in the open, no separate start_kernel, no
#      kitty_attach with a tty, no probe after the warm-up, the kernel's
#      phases in core.log, VeryLazy after the open on a launch; the notebook
#      no later than the plain .py; JNV_FASTOPEN_INJECT proves the limits bite)
#      lib/open/lazyvim.sh check (real nvim via tmux on the pinned LazyVim
#      fixture, installed on the first run: VimEnter and VeryLazy within 10 s,
#      jupynvim loaded, the merged options offline, no git, curl, wget, npm,
#      tree-sitter, cc or non-LSP node until 2 s after VeryLazy, every pin held)
#      ansi_screen.sh (real nvim via tmux on a terminal that answers OSC 4:
#      the ANSI colors of outputs on the screen, in the terminal's colors and
#      as palette indices with termguicolors off, every form of SGR, a
#      traceback, saved outputs with no cell run, the sequences that are not
#      colors removed, the colors with no terminal answer and with tmux 3.5a's
#      answer, the footer naming Julia, R and Raw, the undo file with the
#      library on and off, the redraw budget, the 16 OSC 4 questions after
#      VimEnter and a progress bar that keeps its color on every frame; the
#      picture of the demo notebook compared with the reference renders)
#      stream_burst_screen.sh (real nvim via tmux: a progress bar rewritten
#      1000 times a second and 100,000 flushed prints end with the 100% bar,
#      the hidden-rows count and the last line on the screen, and every sample
#      taken during the burst shows the cell frames whole)
#      image_blocks_screen.sh (real nvim via tmux: text mode with 17,960 and
#      3600 groups in Neovim's table first, the block characters of a cell
#      with no group read back from the screen with its colours)
#      image_text_screen.sh (real nvim via tmux: a stored notebook with plot.png
#      in text mode, by option and in a terminal without graphics, the half-block
#      rows read back with their colours equal to a golden)
#      image_screen.sh (real nvim via tmux under the pixel harness's relay: the
#      six image types stored and from a kernel, aspect, the shared-memory,
#      temporary-file and direct media, animation traffic, lazy loading and the
#      memory budget, narrow windows, leaks, a plain tmux grid, the slow link
#      after CTRL-Z, cell sizes with leftover pixels, scale 2, terminals that
#      answer no XTVERSION or have no graphics, the colour scheme, and
#      Neovim 0.11.5 where one is installed)
#      image_measure.sh (the image pipeline's measured budgets, each decided
#      by perfclock's rule: the numbers of the tree before at 0.5, 2 and 5 MB
#      and the library's, no converter or character-art process, the GIF's PREPARE,
#      an off-screen GIF silent for 30 s, a 5 MB PNG output's UI thread time
#      and time to the screen, the open time of 40 plots, typing over a 60 KB/s
#      link beside a GIF, nonstop scrolling beside a GIF on Neovim 0.11.5, and
#      the budgets of image_perf.rs)
#      image_linux.sh (in a Debian container with Neovim 0.11.5 for Linux
#      arm64 and the library built for it: the fc-match questions of an SVG
#      with text, asked of the machine's program and never of one on PATH
#      beside it; one SKIP line where docker or the cross toolchain is missing)
#      native_screen.sh (real nvim via tmux: the library's artifact and C ABI
#      checks, typing while a job runs, silent panics, :qa! with a job
#      running, and the notebook drawn the same without the library)
#      signing_screen.sh (real nvim via tmux: a remote deploy of a tampered
#      release refused in one line, a good one updated and answering, its
#      download's notice shown while the download runs, both in their short
#      forms at 50 columns, a release cache that cannot be written;
#      connects typed and from mappings, also under 'cmdheight' 0; the auth
#      split and its bar, which ends with the auth; a session profile,
#      :JupynvimUseJob and :JupynvimGrep; a refused deploy with no backend
#      on the remote, whose refusal stays the last line, and a reconnect
#      that deploys again; dev_core where cargo cannot start; a deploy
#      longer than the explorer's listing guard, which still lists; a
#      remote other than Linux, which gets nothing uploaded, with a backend
#      there and with none, a real Ctrl-C at the probe, during the download
#      and during the upload; auto_install = false, which uploads nothing; a
#      refused deploy in the snacks picker explorer; none of them stops at a
#      hit-enter prompt; the commands that need a backend that cannot start,
#      which leave the refusal held; :JupynvimInstall and the
#      install on first use of a tampered and of a good release; a :w, an
#      :edit and a quickfix jump with the link gone, which say why, held;
#      a WARN or an ERROR held in a float above the message row
#      at 'cmdheight' 0 and 1, under a literal :silent, past a later line, a
#      mode message and another plugin's echo, until a key typed past its
#      grace, and at 'cmdheight' 0 the download's and the update's lines in
#      that float until the next notice or a key; in six lanes at once)
#      lanes_spec.sh (stand-in lanes: a failure in any lane of signing_screen
#      fails the section, a killed lane is named, and signing_screen starts
#      every lane it has)
#      deploy_real_ssh_spec.sh (the remote deploy over a real sshd on 127.0.0.1
#      and a real ControlMaster: a cold and a warm deploy, the backend
#      answering over the master, a remote that exits with the upload
#      unread, floods on stdout and stderr at the probe, a remote noisy on
#      stderr and what it prints there not holding the UI thread, the master
#      killed mid-upload; skipped where sshd cannot start)
#      widget_screen.sh (real nvim via tmux: a progress bar live to 100% in
#      its colour, an Output widget's text, and the saved state on a relaunch)
#      connfiles_screen.sh (real nvim via tmux: after :qa, a closed
#      terminal, a killed backend and a killed nvim no kernel runs and no
#      connection file is left)
#      kernel_picker_screen.sh (real nvim via tmux, the real backend and a
#      kernel: a notebook whose kernelspec has no interpreter starts a working
#      one and says so, :JupynvimKernel marks the broken row, choosing it
#      shows the one line and leaves the running kernel)
#      palette_screen.sh (real nvim via tmux: the terminal's background asked
#      by OSC 11 and answered by tmux, the canvas and the 35 tokens from it,
#      no loop, a 'background' the terminal does not share staying as the user
#      set it, the swatches and the title of :JupynvimPalette in their colors,
#      and the terminal turning light)
#      palette_terminal_screen.sh (real nvim via tmux, on a terminal that
#      changes its color without a report: nothing asked before VimEnter, so a
#      'background' set in the config stays when the event loop runs during
#      start-up, a late setup() that moves nothing, a 'background' set right
#      after VimEnter or inside a long vim.wait that stays, a terminal chain
#      that answers the DSR before the OSC 11 question
#      (tests/lib/palette/reorder_pty.py), the canvas learned again when
#      'background' changes, with Neovim's handler alive and gone, the
#      messages of the start-up and their hit-enter prompt still drawn, no
#      screen drawn before a dashboard, the question asked while Neovim
#      starts still the palette's on a slow link after a long VimEnter, a
#      start whose every answer comes late and in order (slowstart), and
#      Neovim's own answer coming late and out of order, judged against a
#      session without jupynvim, after checks that the helper making it
#      refuses every shape it does not mean, takes the edges of the ones it
#      does and counts each OSC 11 question once (lateans))
#      routing_screen.sh (real nvim via tmux: a remote notebook, then a local
#      one; each runs on its own kernel and saves through its own backend)
#      remote_async_open_screen.sh (real nvim via tmux, a remote whose answer
#      is held 400 ms: the placeholder line is on screen within 200 ms of :e,
#      the cells follow the answer, <C-c> stops the open)
#      stream_order_screen.sh (real nvim behind a slow terminal: no escape
#      sequence cut by an image write, gif frames only in view, no graphics
#      written while typing next to a plot)
#      stream_backlog_screen.sh (real nvim behind a terminal slower than a
#      large gif, one slower than a frame per timeout, and one whose first
#      answer comes later than the 30 s lost limit: frames wait for the
#      terminal, memory stays flat, the screen keeps up with the keyboard)
#      stream_suspend_screen.sh (real nvim suspended with CTRL-Z and detached:
#      nothing reaches the terminal the shell has, the gif plays again after
#      fg and after nvim --remote-ui in that terminal, and a --remote-ui
#      terminal elsewhere gets nothing into it)
#      stream_stop_screen.sh (real nvim behind a terminal that answers late
#      or reads slowly: after CTRL-Z, :detach and :qa! with a gif playing, also
#      right after the first frame after fg and after a reattach, no terminal
#      answer reaches the shell)
#      stream_fair_screen.sh (real nvim behind a slow link with two gifs in
#      view: the slow gif is not starved by the fast one)
#      stream_detach_screen.sh (real nvim with a second UI, and with a client
#      on another host: after :detach no terminal answer reaches the shell, and
#      Neovim's log holds no error from a message a client did not know)
#      stream_nomark_screen.sh (real nvim behind a terminal that answers status
#      requests but not XTVERSION, as tmux before 3.2: the first gif plays at
#      once and a quit leaves the shell clean)
#      stream_inject_screen.sh (real nvim on a notebook whose image data carries
#      an escape: nothing of it reaches the terminal)
#      stream_edge_screen.sh (real nvim with a gif whose cell's last line is on
#      the window's last rows, also in a bordered floating window: the screen
#      shows no gif row and no frame is sent)
#      stream_measure_screen.sh (three runs of the cell-box scenarios behind a
#      slow terminal, recorded and replayed by the pixel harness: no cut, no
#      damaged screen, nothing from an off-screen gif, gif frames on their clock)
#      stream_remote_screen.sh (real nvim with only a remote notebook and the
#      plugin loaded after the UI attached, behind a slow terminal: gif frames
#      still wait for the terminal)
#      stream_palette_screen.sh (real nvim behind a slow terminal with a gif
#      playing: the palette's background question still gets its own answer
#      and 'background' stays as the colorscheme set it; and behind a link
#      that needs longer than the question's limit for what the editor wrote
#      before it, a 2 MB plot or a full redraw, on Neovim 0.12 and 0.11.5: the
#      limit counts from when the terminal reached the question; and on a
#      terminal that never answers XTVERSION nothing waits for a marker)
#      restart_screen.sh (real nvim via tmux: the backend killed under an open
#      notebook, the notice on the first row and its color, :w, the crash-loop
#      guard and its log path in 200 column, narrow and 60 column windows
#      and beside another window, :JupynvimRecover, quitting after a
#      recovery, the file equal to the model after :w, a plain crash's exit
#      line for each signal, 60 s of editing that sends nothing until one
#      restore, and the plots an open never fetched shown and saved after a
#      restore)
#      web_screen.sh (real nvim via tmux, for the system WebKit and Chrome:
#      a render that writes nothing to the terminal, typing while a slow
#      render is in flight, a killed helper replaced, :qa ending the helper
#      and its engine processes, and :JupynvimWeb status)
#   6. no leftover processes (nothing a test started is still running, and no
#      test's cleanup had to stop one: checked in every section's run and in
#      this one) and no leftover connection files
#      (nothing in the run's kernel runtime dirs, $TMPDIR/jupynvim-<uid>
#      among them, no old location $TMPDIR/jupynvim: every place is named
#      in tests/lib/suite/connfiles_left.py)
#
# Sections 0 and 1 run first, here: everything after needs the binary (the
# math grammar spec, listed as group 1, is a run of its own like the rest and
# is printed right after the build). Each later section is a run of its own
# (tests/lib/suite/sections.sh), started as
# `bash tests/run_all.sh --section NAME` next to this run, JNV_JOBS at a time
# (1 per CPU, at most 16, of the CPUs the machine has or its cgroup quota
# allows, when JNV_JOBS is unset or empty; JNV_JOBS=1 runs them one after
# another, as one sequential suite did). With more than one at
# a time the undo, boundary, output-view and image screens are split into blocks of cases, each a
# run of its own (tests/lib/screen/screen_lib.sh run_cases, JNV_SHARD). Each section's
# output is printed whole, in the order above, as soon as it and every section
# before it are done; the summary and the exit status are those of a
# sequential run.
#
# A section whose check is a timing that other sections running at once can
# spoil (the stream-measure screen's frame gaps, the timed checks of the image
# specs) may ask to be run again alone:
# with more than one section at a time each first run gets JNV_SECTION_QUIET=FILE,
# and a run that ends 0 after writing a line there runs once more when every
# other run has ended, without it. Its block shows both outputs and the line
# "run_all: NAME is run again alone: <why>", and its status is the second
# run's; a first run that fails is not run again for it (tests/lib/suite/sections.sh).
# This script drops a JNV_SECTION_QUIET it was started with.
#
# On a CI runner a section can fail because of what ran beside it alone. With
# JNV_SUITE_RERUN=1 (tests/ci/run_suite.sh gives it on a GitHub runner, where
# GITHUB_ACTIONS=true) and more than one section at a time, a section whose run
# failed runs once more, alone, after every other run has ended, and that run
# decides: its block shows both outputs and "run_all: NAME is run again alone:
# it failed beside other sections (rc=N)", and the summary names it, after the
# sections, "FLAKY: NAME failed beside other sections and passed alone" or
# "FAIL: NAME failed beside other sections and again alone"; the RESULTS line
# counts the second run's verdict. The leftover checks and the run hygiene are
# never run again. Without it nothing is run again for failing, and the section
# runs never get it.
#
# A suite in parts, for CI jobs that run side by side: JNV_SUITE_PART=K/N runs
# part K of N. Every step (the jnv_sec_step lines below) and every section of
# the table is in exactly one part, or in every part (the build every section
# needs, the leftover check of the part's own run), split by their costs so the
# parts cost about the same, and the same way on every run and every machine
# (tests/lib/suite/sections.sh). A part's run is a suite as above with only its
# own steps and sections: its RESULTS line counts them and its exit status is
# theirs; its summary ends with the PART line and the part of every step and
# section of the whole suite, which tests/ci/check_log.py reads to check the
# parts' logs as one run. JNV_SUITE_PART unset or empty is the whole suite; a
# value that is not K/N (1 <= K <= N <= 99) stops the suite before anything
# runs (exit 2). The section runs never get the variable.
#
#   bash tests/run_all.sh                   the suite
#   bash tests/run_all.sh --list            the sections after the build (of
#                                           part K with JNV_SUITE_PART=K/N)
#   bash tests/run_all.sh --parts N         the split into N parts: the part
#                                           (or every), name and cost of every
#                                           step and section, in print order
#   bash tests/run_all.sh --section NAME    one of them, in a run of its own
#                                           (the backend integration needs
#                                           the conda env jupynvim active)
#
# Every run is isolated (tests/lib/suite/test_env.sh): its own run dir in the
# caller's temp dir for TMPDIR, the XDG, Jupyter and IPython dirs and the
# logs, its own python3 kernelspec and a private tmux server per screen test,
# so two runs at once never share a path or a process. The user's own state
# is never written; this run reads it only to copy the python3 kernelspec,
# the matplotlib font cache and the treesitter parsers (on macOS the backend
# also still lists the user's kernelspecs), and every section's run takes
# them from this run, whatever JUPYNVIM_TEST_TS_SITE says (a copy; on Linux
# the parsers are hard linked). Only
# processes the run started are ever stopped. The run dir is removed at exit,
# also on Ctrl-C. With more than one section at a time, Ctrl-C (or Ctrl-\), or
# a TERM or HUP sent to this script's pid alone, stops every section run as
# soon as it has run its own exit (5 to 11 s measured at a 1-minute load of 93
# to 122 on 16 CPUs, 2 to 8 s at a load under 20: the runs' own exit hooks
# and cleanup, which a loaded machine stretches; a process of one still there
# 3 to 4 s after the TERM gets KILL; a run already in its own exit is left to
# finish it, and a process the stop's listings missed is found under its run
# and stopped after the TERM) and each removes its run; a second
# Ctrl-C, or the hangup of a terminal closed after the first, while it waits
# cuts the waits short and the KILL still goes to what is left. The stop
# names each run it took and passes on the last lines that run printed. With
# JNV_JOBS=1 a TERM or HUP to the pid alone takes effect once the section
# running in the foreground returns. Ctrl-Z stops only this script: the
# section runs in flight (sessions of their own, as in CI) go on. A run that
# is killed outright is cleaned up by the next run's setup, but the section
# runs in flight at that moment are not stopped: a KILL of this script or of
# its process group leaves them to finish on their own (each removes its own
# run when it ends, up to the longest section's time); stop a suite with INT,
# QUIT, TERM or HUP. To check two or more suites at once:
# bash tests/run_concurrent.sh [N]
#
# All must pass for the suite to succeed.

set -u
cd "$(dirname "$0")/.." || exit 2
ROOT="$(pwd)"
# Every run gets its own dirs (TMPDIR, XDG, Jupyter, IPython, logs), its own
# python3 kernelspec and private tmux servers; the exit hook it installs
# stops what is left of the run and removes the run dir.
source "$ROOT/tests/lib/suite/test_env.sh"
# The section runner: each section after the build a run of its own.
source "$ROOT/tests/lib/suite/sections.sh"
# The parts the long restart specs run in, and their commands in the table.
source "$ROOT/tests/lib/restart/restart_parts.sh"
# The machine factor of the timed checks (jnv_machine_factor below, once for the whole run).
source "$ROOT/tests/lib/suite/machine_factor.sh"

PASS=0
FAIL=0
SECTIONS=()

section() {
  local name="$1"
  local rc="$2"
  if [ "$rc" -eq 0 ]; then
    PASS=$((PASS + 1))
    SECTIONS+=("PASS: $name")
    echo
    echo "✓ $name"
  else
    FAIL=$((FAIL + 1))
    SECTIONS+=("FAIL: $name (rc=$rc)")
    echo
    echo "✗ $name (rc=$rc)"
  fi
}

# spec_out NAME RC OUTPUT: what a headless spec printed. Its whole output is
# kept in the run dir (specs/NAME.log; JNV_KEEP_RUN=1 keeps the dir) and,
# when JNV_SPEC_LOGS names a dir, also in JNV_SPEC_LOGS/<run id>/NAME.log
# (the suite's run id when a suite started this run: JNV_SPEC_RUN_ID),
# which outlives the run; its last line is shown. When it failed, its FAIL
# lines are shown too, so the log names the check, or its last 15 lines
# when it stopped before reporting any (a Lua error). A FAIL line that follows
# image escapes on the same log line (a backslash ends them) is read too.
# Its REPORT lines (a measurement over its limit on a GitHub runner, within
# 3 times it: tests/lib/suite/machine_factor.lua) are shown whether it passed
# or failed, before its FAIL lines, for tests/ci/check_log.py to list.
spec_out() {
  local name="$1" rc="$2" out="$3" fails="" reports d
  for d in "$JNV_RUN_ROOT/specs" ${JNV_SPEC_LOGS:+"$JNV_SPEC_LOGS/${JNV_SPEC_RUN_ID:-$JNV_RUN_ID}"}; do
    mkdir -p "$d" 2>/dev/null && printf '%s\n' "$out" > "$d/$name.log"
  done
  reports="$(printf '%s\n' "$out" | grep -aoE '(^|\\)REPORT .*' | sed 's/^\\//' | head -n 40)"
  if [ "$rc" -ne 0 ]; then
    fails="$(printf '%s\n' "$out" | grep -aoE '(^|\\)FAIL[: ].*' | sed 's/^\\//' | head -n 40)"
    if [ -z "$fails" ]; then
      printf '%s\n' "$out" | tail -n 15
      return 0
    fi
    [ -z "$reports" ] || printf '%s\n' "$reports"
    printf '%s\n' "$fails"
  elif [ -n "$reports" ]; then
    printf '%s\n' "$reports"
  fi
  printf '%s\n' "$out" | tail -n 1
}

# Every headless nvim gets a deadline. A spec that hangs, the way a render
# loop once spun forever, fails its section instead of stalling the suite.
# If nvim cannot be executed at all, perl's exec fails and a bare -e script
# would exit 0, a silent pass; exit 127 instead.
nv() { perl -e 'alarm 300; exec { $ARGV[0] } @ARGV or do { print STDERR "exec $ARGV[0]: $!\n"; exit 127 }' nvim "$@"; }

# lua_e2e: the e2e spec writes its verdict to a status file
lua_e2e() {
  local status_file lua_rc status
  status_file="$(mktemp "$TMPDIR/jupynvim_lua_status.XXXXXX")"
  JUPYNVIM_TEST_STATUS_FILE="$status_file" \
    nv --headless -u NONE -c "luafile $ROOT/tests/e2e/lua_e2e.lua" -c 'qa!' 2>&1
  lua_rc=$?
  if [ -f "$status_file" ]; then
    status=$(head -n1 "$status_file")
    rm -f "$status_file"
    [ "$status" = "PASS" ]
    return
  fi
  return "$lua_rc"
}

# The headless Kitty graphics harness (tests/lib/vkitty): its own python,
# resolved by jnv_vkitty_python (numpy, Pillow with raqm, fontTools; see
# tests/lib/vkitty/requirements.txt). No tmux and no nvim are used. It takes
# about 45 s of case time (41 to 45 s measured at load averages of 6 to 30);
# the vkitty screen test about 55 s.
vkitty_spec() {
  local py vk_out vk_rc
  source "$ROOT/tests/lib/vkitty/python.sh"
  py="$(jnv_vkitty_python)" || return 1
  vk_out=$("$py" -I "$ROOT/tests/spec/vkitty/vkitty_spec.py" 2>&1); vk_rc=$?
  echo "$vk_out" | grep -E '^(FAIL|REPORT |ok perf(clock)?/|[0-9]+ timed cases undecided)'
  echo "$vk_out" | tail -1
  return "$vk_rc"
}

# marker_spec SPEC MARKER: a spec judged by the marker it prints. SPEC is its
# path under tests/ without .lua; its output goes through spec_out under the
# spec's name, the last part of SPEC
marker_spec() {
  local out rc
  out=$(nv --headless -u NONE -c "luafile $ROOT/tests/$1.lua" -c 'qa!' 2>&1)
  echo "$out" | grep -q "$2"; rc=$?
  spec_out "${1##*/}" "$rc" "$out"
  return "$rc"
}

# exit_spec SPEC: these exit on their own, `qa!` when they pass and `cquit 1`
# when a check fails, so the exit code is the verdict. The trailing `cquit 3`
# only runs when the spec never reached its own exit: a Lua error aborts the
# chunk, and with a plain `qa!` there that crash used to count as a pass.
# SPEC is its path under tests/ without .lua; its output goes through
# spec_out under the spec's name, the last part of SPEC.
exit_spec() {
  local out rc
  out=$(nv --headless -u NONE -c "luafile $ROOT/tests/$1.lua" -c 'cquit 3' 2>&1)
  rc=$?
  spec_out "${1##*/}" "$rc" "$out"
  return "$rc"
}

# answers_real SERVERS: the real-server cases of answers_spec.lua (tests/spec/lsp/answers_real_spec.lua) for the servers named, a
# comma list (JNV_ANSWERS_SERVERS)
answers_real() {
  JNV_ANSWERS_SERVERS="$1" exit_spec spec/lsp/answers_real_spec
}

# resolve_part PART: one half of tests/spec/lsp/resolve_spec.lua (JNV_RESOLVE_PART, text or notebook), its log under
# the name of the half
resolve_part() {
  local out rc
  out=$(JNV_RESOLVE_PART="$1" nv --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/resolve_spec.lua" -c 'cquit 3' 2>&1)
  rc=$?
  spec_out "resolve_spec_$1" "$rc" "$out"
  return "$rc"
}

# The remote container case needs docker and a backend cross-built for Linux,
# which the macOS runners of the CI lack, so it is a release check
# (bash tests/container/remote/remote_container.sh), not a section here. What
# this keeps true is that the script and its spec still parse.
remote_container_parses() {
  bash -n "$ROOT/tests/container/remote/remote_container.sh" \
    && nv --headless -u NONE -c "lua local f, e = loadfile('$ROOT/tests/spec/remote/remote_container_spec.lua'); if not f then io.stderr:write(e .. '\n'); vim.cmd('cquit 1') end" -c 'qa!' 2>&1
}

# The remote matrix needs docker, a Linux library and backend cross-built here and the
# network once, so it is a release check (bash tests/container/remote/remote_matrix.sh).
# What this keeps true is its case list, its exit without docker, ssh_tee.py and the
# checks of matrix_check.py. The spec needs the harness python (numpy, Pillow, fontTools).
remote_matrix_spec() {
  local py
  source "$ROOT/tests/lib/vkitty/python.sh"
  py="$(jnv_vkitty_python)" || return 1
  "$py" -I "$ROOT/tests/spec/remote/remote_matrix_spec.py" 2>&1 | grep -E '^(FAIL|REMOTE MATRIX|ALL REMOTE MATRIX|Traceback)'
  return "${PIPESTATUS[0]}"
}

# ── the steps this script's own shell runs ─────────────
# Sections 0, 1 and 6 below, in print order, as the split of a suite in parts
# (JNV_SUITE_PART) weighs them: a step that a run in parts leaves to one part
# runs there only (its code is in an `if jnv_sec_on NAME` block), and `every`
# is a step each part runs (the build every later section needs, and the
# leftover check, which is the part's own run's). A step runs alone, holding up
# its part for its whole time, so its cost is in the table's seconds of
# sections that time stands for on the macos-15 runner, the slowest CI machine:
# that runner runs 3 sections at once, each 1.4 times the cost below (the
# beta.2 run), so a step costs 2.1 times its seconds there (cargo test 952 s,
# web engine 1683 s, web timing 245 s, the audits 0.2 to 11 s each). A new
# step is one line here and its `section` call in such a block.
jnv_sec_step "isolation audit" 23
jnv_sec_step "gitignore spec" 1
jnv_sec_step "ci spec" 17
jnv_sec_step "audit rules spec" 5
jnv_sec_step "layout audit" 1
jnv_sec_step "module names audit" 1
jnv_sec_step "image docs audit" 13
jnv_sec_step "shell portability audit" 6
jnv_sec_step "cargo test" 2000
jnv_sec_step "cargo build" every
jnv_sec_step "web engine" 3534
jnv_sec_step "web timing" 515

# ── the sections after the build, in print order ───────
# A new section is one jnv_sec_add line: group, name, the whole seconds it
# takes alone (the longest start first), how many runs its cases are split
# into when sections run in parallel (1, or more for a screen test whose
# cases go through screen_lib.sh run_cases), and its command.
# Group 1 has no header of its own: this section is printed right after the build, as in
# the sequential suite. The spec runs its cargo without the conda env's compilers and
# tools (its sys_path), so the env a section's run inherits does not matter.
jnv_sec_add 1 "math grammar spec" 15 1 bash "$ROOT/tests/spec/markdown/mathgrammar_spec.sh"
jnv_sec_group 2 "── 2/6 backend integration (Python ↔ Rust binary) + connection files + isolation spec + sections spec ─"
# (python -u: a section's output is a file, which Python block-buffers, and a
# traceback on stderr would land above the check lines printed before it)
jnv_sec_add 2 "backend integration" 16 1 python -u tests/e2e/backend_integration.py
jnv_sec_add 2 "widget protocol" 41 1 python -u tests/e2e/widget_protocol.py
jnv_sec_add 2 "stream batches" 43 1 python -u tests/e2e/stream_batches.py
jnv_sec_add 2 "kernel stall" 31 1 python -u tests/e2e/kernel_stall.py
jnv_sec_add 2 "connection files" 48 1 python -u tests/e2e/connfiles_spec.py
# G1-138: cell 2 run as cell 1's first output arrives. The wait before cell 2
# is random per run (0 to 9 ms), so cell 2 lands at another moment of cell 1's
# end each time.
jnv_sec_add 2 "reserved execute" 60 1 python -u tests/e2e/reserved_execute_e2e.py --kernel ipy-reserved --runs 40 --fresh --c2-delay-ms 0,9
jnv_sec_add 2 "isolation spec" 66 1 bash "$ROOT/tests/spec/suite/isolation_spec.sh"
jnv_sec_add 2 "spec_out spec" 1 1 bash "$ROOT/tests/spec/suite/spec_out_spec.sh"
jnv_sec_add 2 "runner rule spec" 2 1 bash "$ROOT/tests/spec/suite/runner_rule_spec.sh"
jnv_sec_add 2 "release signing spec" 7 1 bash "$ROOT/tests/spec/signing/release_sign_spec.sh"
jnv_sec_add 2 "timed beside spec" 130 1 bash "$ROOT/tests/spec/suite/timed_beside_spec.sh"
jnv_sec_add 2 "image timed beside spec" 65 1 bash "$ROOT/tests/spec/suite/image_beside_spec.sh"
jnv_sec_add 2 "sections spec" 98 1 bash "$ROOT/tests/spec/suite/sections_spec.sh"
jnv_sec_add 2 "web_engines spec" 12 1 bash "$ROOT/tests/spec/web/web_engines_spec.sh"
jnv_sec_group 3 "── 3/6 lua e2e (headless nvim) ─"
jnv_sec_add 3 "lua e2e" 34 1 lua_e2e
# The frame clock under a stream burst, on a real editor with a UI attached.
jnv_sec_add 3 "redraw rate" 35 1 python -u tests/e2e/redraw_rate.py
jnv_sec_group 4 "── 4/6 cell-ui + markdown + remote-hl specs (headless nvim) ─"
jnv_sec_add 4 "cell-ui spec" 3 1 marker_spec spec/cells/cellui_spec "ALL CELL-UI CHECKS PASSED"
jnv_sec_add 4 "markdown spec" 1 1 marker_spec spec/markdown/markdown_spec "ALL MARKDOWN CHECKS PASSED"
jnv_sec_add 4 "cell-ops spec" 95 1 marker_spec spec/cells/cellops_spec "ALL CELL-OPS CHECKS PASSED"
jnv_sec_add 4 "remote-hl spec" 1 1 marker_spec spec/remote/remote_hl_spec "ALL REMOTE-HL CHECKS PASSED"
jnv_sec_add 4 remote_pick_open_spec 1 1 exit_spec spec/remote/remote_pick_open_spec
jnv_sec_add 4 remote_open_layout_spec 1 1 exit_spec spec/remote/remote_open_layout_spec
jnv_sec_add 4 remote_async_open_spec 60 1 exit_spec spec/remote/remote_async_open_spec
jnv_sec_add 4 dispatch_keys_spec 1 1 exit_spec spec/cells/dispatch_keys_spec
jnv_sec_add 4 deploy_probe_spec 2 1 exit_spec spec/remote/deploy_probe_spec
jnv_sec_add 4 backend_startup_spec 1 1 exit_spec spec/backend/backend_startup_spec
jnv_sec_add 4 kernel_start_spec 20 1 exit_spec spec/open/kernel_start_spec
jnv_sec_add 4 kernel_choice_spec 10 1 exit_spec spec/backend/kernel_choice_spec
jnv_sec_add 4 rpc_blocking_spec 10 1 exit_spec spec/backend/rpc_blocking_spec
jnv_sec_add 4 probes_spec 5 1 exit_spec spec/open/probes_spec
jnv_sec_add 4 fast_open_spec 30 1 exit_spec spec/open/fast_open_spec
jnv_sec_add 4 first_frame_spec 40 1 exit_spec spec/open/first_frame_spec
jnv_sec_add 4 run_while_starting_spec 40 1 exit_spec spec/open/run_while_starting_spec
jnv_sec_add 4 lazyvim_fixture_spec 2 1 exit_spec spec/open/lazyvim_fixture_spec
jnv_sec_add 4 rpc_reader_spec 8 1 exit_spec spec/backend/rpc_reader_spec
jnv_sec_add 4 rpc_garbage_spec 2 1 exit_spec spec/backend/rpc_garbage_spec
jnv_sec_add 4 keymap_override_spec 6 1 exit_spec spec/cells/keymap_override_spec
jnv_sec_add 4 image_b64_spec 4 1 exit_spec spec/outputs/image_b64_spec
jnv_sec_add 4 reopen_lsp_spec 16 1 exit_spec spec/lsp/reopen_lsp_spec
jnv_sec_add 4 bridge_text_spec 24 1 exit_spec spec/lsp/bridge_text_spec
jnv_sec_add 4 bridge_notebook_spec 42 1 exit_spec spec/lsp/bridge_notebook_spec
jnv_sec_add 4 kernel_wait_spec 45 1 exit_spec spec/lsp/kernel_wait_spec
jnv_sec_add 4 kernel_cursor_spec 1 1 exit_spec spec/lsp/kernel_cursor_spec
jnv_sec_add 4 translate_spec 30 1 exit_spec spec/lsp/translate_spec
jnv_sec_add 4 edit_spec 25 1 exit_spec spec/lsp/edit_spec
jnv_sec_add 4 save_spec 60 1 exit_spec spec/lsp/save_spec
jnv_sec_add 4 save_plugins_spec 70 1 exit_spec spec/lsp/save_plugins_spec
jnv_sec_add 4 answers_spec 55 1 exit_spec spec/lsp/answers_spec
# the real servers of answers_spec take minutes (JUPYNVIM_TEST_LSP_ENV set; with it unset each prints SKIP at once): a
# section for each group of them, each well under the 300 s a spec may run when the suite loads the machine
jnv_sec_add 4 answers_real_py 45 1 answers_real ty,pyright,pylsp
jnv_sec_add 4 answers_real_basedpyright 33 1 answers_real basedpyright
jnv_sec_add 4 answers_real_julials 42 1 answers_real julials
jnv_sec_add 4 answers_real_r 32 1 answers_real r_language_server
jnv_sec_add 4 answers_real_r_0318 32 1 answers_real r_language_server_0318
# the resolves of resolve_spec.lua, a section for each half (together they would come near the 300 s a spec may run)
jnv_sec_add 4 resolve_spec_notebook 82 1 resolve_part notebook
jnv_sec_add 4 resolve_spec_text 45 1 resolve_part text
jnv_sec_add 4 env_spec 118 1 exit_spec spec/lsp/env_spec
jnv_sec_add 4 attach_spec 34 1 exit_spec spec/lsp/attach_spec
jnv_sec_add 4 root_spec 5 1 exit_spec spec/lsp/root_spec
jnv_sec_add 4 lsp_servers_spec 95 1 bash "$ROOT/tests/spec/lsp/lsp_servers_spec.sh"
jnv_sec_add 4 edit_nav_spec 3 1 exit_spec spec/cells/edit_nav_spec
jnv_sec_add 4 multi_image_spec 6 1 exit_spec spec/outputs/multi_image_spec
jnv_sec_add 4 cellbox_spec 25 1 exit_spec spec/cells/cellbox_spec
jnv_sec_add 4 diag_rows_spec 2 1 exit_spec spec/cells/diag_rows_spec
jnv_sec_add 4 install_spec 28 1 exit_spec spec/install/install_spec
jnv_sec_add 4 output_cache_spec 1 1 exit_spec spec/outputs/output_cache_spec
jnv_sec_add 4 stale_output_e2e 4 1 exit_spec e2e/stale_output_e2e
jnv_sec_add 4 output_view_spec 5 1 exit_spec spec/outputs/output_view_spec
jnv_sec_add 4 html_table_spec 2 1 exit_spec spec/outputs/html_table_spec
jnv_sec_add 4 config_comment_spec 1 1 exit_spec spec/outputs/config_comment_spec
jnv_sec_add 4 pixi_env_spec 1 1 exit_spec spec/backend/pixi_env_spec
jnv_sec_add 4 release_version_spec 3 1 exit_spec spec/install/release_version_spec
jnv_sec_add 4 native_spec 21 1 exit_spec spec/native/native_spec
jnv_sec_add 4 widget_spec 6 1 exit_spec spec/widgets/widget_spec
jnv_sec_add 4 widget_e2e 7 1 exit_spec e2e/widget_e2e
jnv_sec_add 4 palette_spec 15 1 exit_spec spec/palette/palette_spec
jnv_sec_add 4 routing_spec 51 1 exit_spec spec/remote/routing_spec
jnv_sec_add 4 stream_writer_spec 59 1 exit_spec spec/stream/stream_writer_spec
jnv_sec_add 4 stream_palette_spec 7 1 exit_spec spec/stream/stream_palette_spec
jnv_sec_add 4 image_model_spec 2 1 exit_spec spec/outputs/image_model_spec
jnv_sec_add 4 image_pipeline_spec 25 1 exit_spec spec/outputs/image_pipeline_spec
jnv_sec_add 4 image_term_spec 1 1 exit_spec spec/outputs/image_term_spec
jnv_sec_add 4 image_tmux_spec 60 1 exit_spec spec/outputs/image_tmux_spec
jnv_sec_add 4 image_anim_spec 11 1 exit_spec spec/outputs/image_anim_spec
jnv_sec_add 4 image_open_spec 2 1 exit_spec spec/outputs/image_open_spec
jnv_sec_add 4 image_lazy_spec 20 1 exit_spec spec/outputs/image_lazy_spec
jnv_sec_add 4 outtext_spec 11 1 exit_spec spec/outputs/outtext_spec
jnv_sec_add 4 stream_text_spec 6 1 exit_spec spec/outputs/stream_text_spec
jnv_sec_add 4 frame_clock_spec 13 1 exit_spec spec/cells/frame_clock_spec
jnv_sec_add 4 ansi_spec 11 1 exit_spec spec/outputs/ansi_spec
jnv_sec_add 4 jitguard_spec 60 1 exit_spec spec/jit/jitguard_spec
jnv_sec_add 4 signing_spec 5 1 exit_spec spec/signing/signing_spec
jnv_sec_add 4 deploy_sign_spec 140 1 exit_spec spec/signing/deploy_sign_spec
jnv_sec_add 4 explorer_list_spec 16 1 exit_spec spec/remote/explorer_list_spec
jnv_sec_add 4 log_spec 2 1 exit_spec spec/backend/log_spec
jnv_sec_add 4 web_spec 15 1 exit_spec spec/web/web_spec
# The restart specs start real backends and kernels: the long ones run as
# parts, a section each with the whole hang guard, and one section per spec in
# parts checks that the parts take every case (tests/lib/restart/restart_parts.sh;
# restart_parts_spec.sh checks these lines against the parts' words).
jnv_sec_add 4 "restart parts" 19 1 bash "$ROOT/tests/spec/restart/restart_parts_spec.sh"
jnv_sec_add 4 restore_model_spec 3 1 jnv_restart_part spec/restart/restore_model_spec - -
jnv_sec_add 4 stand_in_spec 12 1 jnv_restart_part spec/restart/stand_in_spec - -
jnv_sec_add 4 rpc_recover_spec 27 1 jnv_restart_part spec/restart/rpc_recover_spec - -
jnv_sec_add 4 restart_spec.start 67 1 jnv_restart_part spec/restart/restart_spec - I3
jnv_sec_add 4 restart_spec.I3 33 1 jnv_restart_part spec/restart/restart_spec I3 I3c
jnv_sec_add 4 restart_spec.I3c 34 1 jnv_restart_part spec/restart/restart_spec I3c I3e
jnv_sec_add 4 restart_spec.I3e 39 1 jnv_restart_part spec/restart/restart_spec I3e I3g
jnv_sec_add 4 restart_spec.I3g 21 1 jnv_restart_part spec/restart/restart_spec I3g I3i
jnv_sec_add 4 restart_spec.I3i 45 1 jnv_restart_part spec/restart/restart_spec I3i I3m
jnv_sec_add 4 restart_spec.I3m 45 1 jnv_restart_part spec/restart/restart_spec I3m I3q
jnv_sec_add 4 restart_spec.I3q 39 1 jnv_restart_part spec/restart/restart_spec I3q stall
jnv_sec_add 4 restart_spec.stall 42 1 jnv_restart_part spec/restart/restart_spec stall J
jnv_sec_add 4 restart_spec.J 12 1 jnv_restart_part spec/restart/restart_spec J S
jnv_sec_add 4 restart_spec.S 11 1 jnv_restart_part spec/restart/restart_spec S X3
jnv_sec_add 4 restart_spec.X3 18 1 jnv_restart_part spec/restart/restart_spec X3 BD
jnv_sec_add 4 restart_spec.BD 28 1 jnv_restart_part spec/restart/restart_spec BD R50
jnv_sec_add 4 restart_spec.R50 120 1 jnv_restart_part spec/restart/restart_spec R50 -
jnv_sec_add 4 "restart_spec: its parts take every case" 1 1 jnv_restart_count spec/restart/restart_spec
jnv_sec_add 4 restart_guard_spec.start 35 1 jnv_restart_part spec/restart/restart_guard_spec - G9
jnv_sec_add 4 restart_guard_spec.G9 32 1 jnv_restart_part spec/restart/restart_guard_spec G9 -
jnv_sec_add 4 "restart_guard_spec: its parts take every case" 1 1 jnv_restart_count spec/restart/restart_guard_spec
jnv_sec_add 4 restart_guard2_spec.start 31 1 jnv_restart_part spec/restart/restart_guard2_spec - G26e
jnv_sec_add 4 restart_guard2_spec.G26e 33 1 jnv_restart_part spec/restart/restart_guard2_spec G26e G31
jnv_sec_add 4 restart_guard2_spec.G31 52 1 jnv_restart_part spec/restart/restart_guard2_spec G31 G38
jnv_sec_add 4 restart_guard2_spec.G38 14 1 jnv_restart_part spec/restart/restart_guard2_spec G38 G40b
jnv_sec_add 4 restart_guard2_spec.G40b 34 1 jnv_restart_part spec/restart/restart_guard2_spec G40b G41
jnv_sec_add 4 restart_guard2_spec.G41 21 1 jnv_restart_part spec/restart/restart_guard2_spec G41 G42
jnv_sec_add 4 restart_guard2_spec.G42 15 1 jnv_restart_part spec/restart/restart_guard2_spec G42 G43
jnv_sec_add 4 restart_guard2_spec.G43 8 1 jnv_restart_part spec/restart/restart_guard2_spec G43 G44
jnv_sec_add 4 restart_guard2_spec.G44 31 1 jnv_restart_part spec/restart/restart_guard2_spec G44 G49
jnv_sec_add 4 restart_guard2_spec.G49 28 1 jnv_restart_part spec/restart/restart_guard2_spec G49 -
jnv_sec_add 4 "restart_guard2_spec: its parts take every case" 1 1 jnv_restart_count spec/restart/restart_guard2_spec
jnv_sec_add 4 write_chain_spec 77 1 jnv_restart_part spec/restart/write_chain_spec - -
jnv_sec_add 4 "remote container case parses" 1 1 remote_container_parses
jnv_sec_add 4 "remote matrix spec" 6 1 remote_matrix_spec
jnv_sec_add 4 api_spec 23 1 exit_spec spec/api/api_spec
jnv_sec_add 4 api_notebook_spec 38 1 exit_spec spec/api/api_notebook_spec
jnv_sec_add 4 api_recipe_spec 9 1 exit_spec spec/api/api_recipe_spec
jnv_sec_add 4 api_queue_spec 34 1 exit_spec spec/api/api_queue_spec
# the pinned LazyVim fixture's bootstrap, with a stand-in nvim and no network
jnv_sec_add 4 "lazyvim bootstrap spec" 10 1 bash "$ROOT/tests/spec/open/lazyvim_bootstrap_spec.sh"
jnv_sec_add 4 "escape scanner" 1 1 python3 -I -u "$ROOT/tests/lib/stream/escape_scan.py" --self-test
jnv_sec_add 4 "vkitty spec" 45 1 vkitty_spec
jnv_sec_group 5 "── 5/6 frame-layout (tmux rendered screen) ─"
jnv_sec_add 5 "frame layout" 11 1 bash "$ROOT/tests/screen/cells/frame_layout.sh"
jnv_sec_add 5 "cellbox screen" 1740 27 bash "$ROOT/tests/screen/cells/cellbox_screen.sh"
jnv_sec_add 5 "remote-hl screen" 4 1 bash "$ROOT/tests/screen/remote/remote_hl_screen.sh"
jnv_sec_add 5 "edit-nav screen" 34 1 bash "$ROOT/tests/screen/cells/edit_nav_screen.sh"
jnv_sec_add 5 "boundary screen" 121 4 bash "$ROOT/tests/screen/cells/boundary_screen.sh"
jnv_sec_add 5 "undo screen" 370 11 bash "$ROOT/tests/screen/cells/undo_screen.sh"
jnv_sec_add 5 "output-view screen" 73 2 bash "$ROOT/tests/screen/outputs/output_view_screen.sh"
jnv_sec_add 5 "image blocks screen" 42 1 bash "$ROOT/tests/screen/outputs/image_blocks_screen.sh"
jnv_sec_add 5 "image text screen" 50 1 bash "$ROOT/tests/screen/outputs/image_text_screen.sh"
jnv_sec_add 5 "image screen" 449 8 bash "$ROOT/tests/screen/outputs/image_screen.sh"
jnv_sec_add 5 "image measure" 405 1 bash "$ROOT/tests/spec/outputs/image_measure.sh"
jnv_sec_add 5 "image linux" 1 1 bash "$ROOT/tests/container/outputs/image_linux.sh"
jnv_sec_add 5 "styler screen" 9 1 bash "$ROOT/tests/screen/outputs/styler_screen.sh"
jnv_sec_add 5 "queued screen" 54 1 bash "$ROOT/tests/screen/cells/queued_screen.sh"
jnv_sec_add 5 "diagnostic rows screen" 60 1 bash "$ROOT/tests/screen/cells/diag_rows_screen.sh"
jnv_sec_add 5 "run-while-starting screen" 60 1 bash "$ROOT/tests/screen/open/run_while_starting_screen.sh"
# the pinned LazyVim fixture: installed on the first run (the network is used
# once, into tests/.tmp/lazyvim), then checked with a real nvim. The screen
# tests that use it set it up through the same locked call (jnv_lazyvim_home),
# so the order the sections run in does not matter.
jnv_sec_add 5 "lazyvim fixture check" 20 1 bash "$ROOT/tests/lib/open/lazyvim.sh" check
jnv_sec_add 5 "first-frame screen" 100 1 bash "$ROOT/tests/screen/open/first_frame_screen.sh"
jnv_sec_add 5 "ansi screen" 150 5 bash "$ROOT/tests/screen/outputs/ansi_screen.sh"
jnv_sec_add 5 "stream-burst screen" 88 3 bash "$ROOT/tests/screen/outputs/stream_burst_screen.sh"
jnv_sec_add 5 "native screen" 25 1 bash "$ROOT/tests/screen/native/native_screen.sh"
jnv_sec_add 5 "signing screen" 98 1 bash "$ROOT/tests/screen/signing/signing_screen.sh"
jnv_sec_add 5 "lanes spec" 2 1 bash "$ROOT/tests/spec/suite/lanes_spec.sh"
jnv_sec_add 5 "deploy real ssh" 5 1 bash "$ROOT/tests/spec/remote/deploy_real_ssh_spec.sh"
jnv_sec_add 5 "widget screen" 13 1 bash "$ROOT/tests/screen/widgets/widget_screen.sh"
jnv_sec_add 5 "connection-files screen" 7 1 bash "$ROOT/tests/screen/backend/connfiles_screen.sh"
jnv_sec_add 5 "kernel-picker screen" 30 1 bash "$ROOT/tests/screen/backend/kernel_picker_screen.sh"
jnv_sec_add 5 "palette screen" 7 1 bash "$ROOT/tests/screen/palette/palette_screen.sh"
jnv_sec_add 5 "palette terminal screen" 74 1 bash "$ROOT/tests/screen/palette/palette_terminal_screen.sh"
jnv_sec_add 5 "vkitty screen" 60 1 bash "$ROOT/tests/screen/vkitty/vkitty_screen.sh"
jnv_sec_add 5 "routing screen" 22 1 bash "$ROOT/tests/screen/remote/routing_screen.sh"
jnv_sec_add 5 "medium screen" 120 1 bash "$ROOT/tests/screen/remote/medium_screen.sh"
jnv_sec_add 5 "tmux screen" 1310 5 bash "$ROOT/tests/screen/remote/tmux_screen.sh"
jnv_sec_add 5 "upload-pace screen" 320 4 bash "$ROOT/tests/screen/remote/upload_pace_screen.sh"
jnv_sec_add 5 "reattach screen" 90 1 bash "$ROOT/tests/screen/remote/reattach_screen.sh"
# the local and the tmux half of the remote matrix (RM-01, RM-04, RM-07, RM-12): one notebook of four pictures, five
# cases (local, scroll_fold_split, changed_block, tmux, rows)
jnv_sec_add 5 "remote-matrix screen" 100 1 bash "$ROOT/tests/screen/remote/remote_matrix_screen.sh"
jnv_sec_add 5 "fast-open screen" 300 1 bash "$ROOT/tests/screen/open/fast_open_screen.sh"
jnv_sec_add 5 "remote-async-open screen" 60 1 bash "$ROOT/tests/screen/remote/remote_async_open_screen.sh"
jnv_sec_add 5 "stream-order screen" 35 1 bash "$ROOT/tests/screen/stream/stream_order_screen.sh"
jnv_sec_add 5 "stream-backlog screen" 221 1 bash "$ROOT/tests/screen/stream/stream_backlog_screen.sh"
jnv_sec_add 5 "stream-suspend screen" 23 1 bash "$ROOT/tests/screen/stream/stream_suspend_screen.sh"
jnv_sec_add 5 "stream-stop screen" 224 1 bash "$ROOT/tests/screen/stream/stream_stop_screen.sh"
jnv_sec_add 5 "stream-fair screen" 29 1 bash "$ROOT/tests/screen/stream/stream_fair_screen.sh"
jnv_sec_add 5 "stream-detach screen" 88 1 bash "$ROOT/tests/screen/stream/stream_detach_screen.sh"
jnv_sec_add 5 "stream-nomark screen" 16 1 bash "$ROOT/tests/screen/stream/stream_nomark_screen.sh"
jnv_sec_add 5 "stream-inject screen" 3 1 bash "$ROOT/tests/screen/stream/stream_inject_screen.sh"
jnv_sec_add 5 "stream-edge screen" 36 1 bash "$ROOT/tests/screen/stream/stream_edge_screen.sh"
jnv_sec_add 5 "stream-measure screen" 255 1 env JNV_STREAM_DECIDE=1 bash "$ROOT/tests/screen/stream/stream_measure_screen.sh"
jnv_sec_add 5 "stream-remote screen" 19 1 bash "$ROOT/tests/screen/stream/stream_remote_screen.sh"
jnv_sec_add 5 "stream-palette screen" 150 1 bash "$ROOT/tests/screen/stream/stream_palette_screen.sh"
jnv_sec_add 5 "restart screen" 840 22 bash "$ROOT/tests/screen/restart/restart_screen.sh"
jnv_sec_add 5 "web screen" 13 1 bash "$ROOT/tests/screen/web/web_screen.sh"
# the last step, after the table (section 6 below)
jnv_sec_step "no leftover processes" every

case "${1:-}" in
  "") ;;
  # (of part K alone with JNV_SUITE_PART=K/N, which is checked first)
  --list) jnv_sec_part; jnv_sec_list; exit 0 ;;
  --parts) jnv_sec_parts "${2:-}"; exit 0 ;;
  # One section in this run (made fresh by test_env.sh above), then this
  # run's leftover check; the conda env comes from the caller.
  --section) jnv_sec_child "${2:-}" ;;
  *) echo "usage: bash tests/run_all.sh [--list | --parts N | --section NAME]" >&2; exit 2 ;;
esac
# JNV_JOBS and JNV_SUITE_PART checked before anything runs; with a part, the
# table holds the sections of that part alone from here on
jnv_sec_jobs
jnv_sec_part
# How much slower this machine runs than the M3 Max the timed checks' limits were set on, measured once here, before
# anything else runs, and exported to every section (tests/lib/suite/machine_factor.lua): 1.00 on that Mac at rest.
jnv_machine_factor

echo "==================================================="
echo "  jupynvim: comprehensive test suite"
echo "  run dir:  $JNV_RUN_ROOT"
echo "  machine:  x$JNV_MACHINE_INFO"
echo "  kernel:   python3 = $JNV_KERNEL_PYTHON ($JNV_KERNEL_SPEC_SRC)"
echo "  parsers:  ${JNV_TS_SITE:-none}"
echo "  jobs:     $JNV_SEC_JOBS at a time ($JNV_SEC_JOBS_WHY)"
if [ "${JNV_SUITE_RERUN:-}" = 1 ] && [ "$JNV_SEC_JOBS" -gt 1 ]; then
  echo "  reruns:   a section that fails beside others runs again alone, which decides (JNV_SUITE_RERUN=1)"
fi
if [ -n "$JNV_SEC_PART" ]; then echo "  part:     $JNV_SEC_PART (JNV_SUITE_PART): $JNV_SEC_PART_WHY"; fi
echo "==================================================="

# conda's activate functions reference unset vars, so they abort under
# `set -u` (which silently killed the whole suite in non-interactive / CI
# shells). Relax set -u around every conda call.
set +u
# shellcheck disable=SC1091
# Load conda's shell functions from wherever it is installed. An activated
# env exports CONDA_EXE; ~/miniconda3 is the fallback for a clean shell.
if [ -n "${CONDA_EXE:-}" ] && [ -x "$CONDA_EXE" ]; then
  eval "$("$CONDA_EXE" shell.bash hook)"
elif [ -f "$HOME/miniconda3/etc/profile.d/conda.sh" ]; then
  source "$HOME/miniconda3/etc/profile.d/conda.sh"
fi
# Cargo must not see a conda env. The jupynvim env exports CC, LD and LDFLAGS
# for its own clang, whose linker cannot read a newer macOS SDK, so anything
# cargo has to relink fails there. A warm target/ hid that until a rebuild.
# Leave whatever env the caller had active, not just the one we activate.
if command -v conda >/dev/null 2>&1; then
  while [ "${CONDA_SHLVL:-0}" -gt 0 ]; do conda deactivate || break; done
fi
set -u

# ── 0. Isolation audit ──────────────────────────────────
# (each step of a run in parts runs in its own part alone: jnv_sec_step above)
if jnv_sec_any "isolation audit" "gitignore spec" "ci spec" "audit rules spec" "layout audit" \
  "module names audit" "image docs audit" "shell portability audit"; then
  echo
  echo "── 0/6 isolation audit (static) ─"
fi
if jnv_sec_on "isolation audit"; then
  python3 -I "$ROOT/tests/audit/isolation_audit.py" "$ROOT"
  section "isolation audit" "$?"
fi
if jnv_sec_on "gitignore spec"; then
  bash "$ROOT/tests/audit/gitignore_spec.sh"
  section "gitignore spec" "$?"
fi
if jnv_sec_on "ci spec"; then
  python3 -I "$ROOT/tests/spec/ci/ci_spec.py"
  section "ci spec" "$?"
fi
if jnv_sec_on "audit rules spec"; then
  bash "$ROOT/tests/audit/audit_rules_spec.sh"
  section "audit rules spec" "$?"
fi
# the layout: every file in the folder for its kind and area (tests/README.md)
if jnv_sec_on "layout audit"; then
  python3 -I "$ROOT/tests/audit/layout_audit.py" "$ROOT"
  section "layout audit" "$?"
fi
# the module table: init.lua's M gets functions from the modules it installs
# itself into, and a name two of them define is silently replaced by one
if jnv_sec_on "module names audit"; then
  python3 -I "$ROOT/tests/audit/module_names_audit.py" "$ROOT"
  section "module names audit" "$?"
fi
# the README's sentences about images against the code they describe, and the names of the tools the
# pipeline replaced (tests/audit/image_docs_audit.py)
if jnv_sec_on "image docs audit"; then
  python3 -I "$ROOT/tests/audit/image_docs_audit.py" "$ROOT"
  section "image docs audit" "$?"
fi
# the shell scripts against the oldest shells the suite meets: bash 3.2 (/bin/bash on macOS, the bash the GitHub
# runner starts every section with) and dash (/bin/sh on Debian and Ubuntu) (tests/audit/shell_portability_audit.py)
if jnv_sec_on "shell portability audit"; then
  python3 -I "$ROOT/tests/audit/shell_portability_audit.py" "$ROOT"
  section "shell portability audit" "$?"
fi

# A step that runs its own failed parts again alone (a runner's cargo test and
# web engine) writes their FLAKY and FAIL lines here; the summary prints them
# (jnv_sec_rerun_lines).
export JNV_STEP_RERUNS="$JNV_RUN_ROOT/step_reruns"
: > "$JNV_STEP_RERUNS"

# ── 1. Rust ─────────────────────────────────────────────
# The exit status is taken inside the subshell: outside it, PIPESTATUS only
# holds the subshell's own status, which is tail's, which is always 0.
echo
echo "── 1/6 cargo test + build (Rust) ─"
if jnv_sec_on "cargo test"; then
  if [ "${JNV_SUITE_RERUN:-}" = 1 ]; then
    ( cd core && python3 -I "$ROOT/tests/lib/suite/cargo_rerun.py" cargo test --release --workspace --exclude jupynvim-web )
  else
    ( cd core && cargo test --release --workspace --exclude jupynvim-web 2>&1 | tail -20; exit "${PIPESTATUS[0]}" )
  fi
  section "cargo test" "$?"
fi
# Always build, so every later section drives the binary the source describes
# rather than whatever was built last. A no-op when nothing changed. The
# workspace builds libjupynvim next to jupynvim-core; the second build adds
# the fake libraries native_spec loads (examples/libjnv_fake*). It stays
# workspace wide: a build of one package (-p) resolves its dependencies'
# features differently and rewrites libjupynvim, so every later build would
# relink it again.
( cd core && { cargo build --release 2>&1 | tail -3; s1=${PIPESTATUS[0]}
               cargo build --release --examples 2>&1 | tail -3; s2=${PIPESTATUS[0]}
               exit $(( s1 || s2 )); } )
section "cargo build" "$?"
if jnv_sec_on "web engine"; then
  bash "$ROOT/tests/spec/web/web_engines.sh" --cases
  section "web engine" "$?"
fi
if jnv_sec_on "web timing"; then
  bash "$ROOT/tests/spec/web/web_engines.sh" --timing
  section "web timing" "$?"
fi

# Now the conda env, for the Python deps; every section's run inherits it.
set +u
command -v conda >/dev/null 2>&1 && conda activate jupynvim 2>/dev/null
set -u

# ── 2 to 5. The sections, each a run of its own ────────
# A JNV_SECTION_QUIET this run was started with is no section's own: the runner
# gives each first run a file of its own (tests/lib/suite/sections.sh).
unset JNV_SECTION_QUIET
# With JNV_SPEC_LOGS, a headless spec's log goes under this suite's run id,
# also from a section's own run (spec_out)
export JNV_SPEC_RUN_ID="$JNV_RUN_ID"
jnv_sec_run "$ROOT/tests/run_all.sh" section

# ── 6. Run hygiene ──────────────────────────────────────
# A test must stop everything it started. A session or server stop that had
# to kill a process is recorded in the leaks file; anything the run started
# that is still running now (named after the run, or holding a file in the
# run dir) is listed, stopped and fails the section. A process someone else
# started that refers to the run (a tail -F on its log) is named and left
# alone. Every section's run did the same check before it ended; the ones that
# found something (or never got to it) are named first. The suite's run also
# checks that no connection files are left: nothing in the run's kernel
# runtime dirs ($XDG_RUNTIME_DIR/jupynvim, the Jupyter runtime dirs,
# $JUPYNVIM_RUNTIME_DIR/jupynvim, $TMPDIR/jupynvim-<uid> and the other
# per-user names; the full list is in tests/lib/suite/connfiles_left.py) and
# no old location $TMPDIR/jupynvim. Every section's run checks that too.
echo
echo "── 6/6 run hygiene ─"
leak=0
jnv_sec_hygiene || leak=1
if [ -s "$JNV_RUN_ROOT/leaks" ]; then
  echo "processes a test left running (its cleanup stopped them):"; cat "$JNV_RUN_ROOT/leaks"; leak=1
fi
python3 -I "$ROOT/tests/lib/suite/run_procs.py" scan --grace 15 --kill || leak=1
python3 -I "$ROOT/tests/lib/suite/connfiles_left.py" || leak=1
section "no leftover processes" "$leak"

# ── Summary ─────────────────────────────────────────────
echo
echo "==================================================="
echo "  RESULTS: $PASS passed, $FAIL failed"
for s in ${SECTIONS[@]+"${SECTIONS[@]}"}; do echo "    $s"; done
# each section whose run failed beside others and ran again alone (JNV_SUITE_RERUN=1): FLAKY or FAIL
jnv_sec_rerun_lines
# a part of the suite: the PART line and where every step and section of the whole suite runs
jnv_sec_plan_lines
echo "==================================================="

# The exit hook from tests/lib/suite/test_env.sh keeps this status and removes the
# run dir.
exit $FAIL
