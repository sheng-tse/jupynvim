# Image details

This is the reference behind [Images](images.md). Start there for setup and everyday use.

Words this page uses:

- The **library** is `libjupynvim`, the part of jupynvim that Neovim loads into itself. It prepares every image.
- An **escape** is a run of characters that a program writes to the terminal as a command instead of as text.
- **Kitty graphics** is the set of escapes with which a program sends an image to a terminal. The kitty terminal introduced it.
- A **placeholder** is a special character that tells the terminal to draw one piece of an image in its place. The image then moves with the text.
- A **terminal cell** is the space one character takes on the screen. A **half block** is a character that fills half of one, so that each cell shows two colors.
- The **medium** is the way an image's data reaches the terminal, such as shared memory, a file or the terminal's own stream.
- A **client** of tmux is a terminal that shows a tmux session.

`libjupynvim` does the work on an image: it decodes it, resizes it to the pixels it will cover and makes the escapes for the terminal, on worker threads, so the UI thread does not wait for the heavy part, and no converter program is started. `:checkhealth jupynvim` shows what it found (the image kinds it runs, the terminal's cell size, the display scale, the colour scheme, the medium and the terminal's memory), and `:JupynvimRenderStats` counts what was written.

## What shows

PNG, JPEG, GIF, WebP, BMP and SVG, from a kernel's outputs, from a stored notebook and from a markdown cell's `data:` URI. GIFs, APNGs and animated WebPs play (see [Animated images](#animated-images)). A PNG or JPEG of more than 64 million pixels is read in a separate process that keeps at most twice the size it is shown at, up to a billion pixels; a GIF, WebP or BMP over 64 million pixels shows one line that says so.

## Size

An image shows at its natural size: the width and height the output's metadata gives for its type, else its pixels, taken as CSS pixels and multiplied by `image_scale`. It is scaled down, never up, to fit the window's text width, `image_cols`, `image_rows` and 297 columns and rows (the most the placeholder protocol can address), and drawn at the terminal's own pixels.

The terminal's cell size is read at start, on resize and when the window gets focus, so an image covers whole cells without being stretched. On macOS `image_scale = "auto"` is the display's scale, asked at start and when the window gets focus, and remembered for each terminal in `stdpath("state")/jupynvim/cells.json` together with its cell size, so the next open lays its images out at the scale they will have.

## How an image reaches the terminal

When a terminal first shows Neovim, jupynvim asks it three questions in one write, one for each way below, and every upload takes the first of them that the terminal confirmed, once every way before it has been answered with a refusal or has run out of time. Next to the questions it asks the terminal for its name (XTVERSION).

1. Shared memory: the terminal opens an object the library made and reads the picture from it. About 100 bytes go through the terminal however big the picture is.
2. A temporary file, for a terminal that reads files but not shared memory: the same, through a file in `$TMPDIR` (else `/tmp`) that the terminal removes.
3. Directly: the picture compressed with zlib and sent through the terminal's own stream, in chunks, each wrapped for tmux when Neovim runs inside it. Over ssh the terminal cannot open the server's memory or files, so this is what a server gets, with no setting. The question is a one-pixel transmission, which a terminal that draws images takes.

### Which terminal it is

Which terminal this is decides whether anything is drawn at all, because an answer to a question does not say that the terminal draws pictures from Unicode placeholders (WezTerm and Konsole answer yes and draw none). jupynvim takes the name from, in this order:

- Inside tmux, the terminals of the clients that show the pane (tmux answers XTVERSION itself, so its answer says nothing of the terminal).
- Outside tmux, the terminal's own XTVERSION answer once it came: a name with `ghostty` in it, or one that starts with `kitty`, is such a terminal, and any other name is another terminal.
- Until then, and where the terminal gives no answer, the environment: `TERM_PROGRAM` or `TERM` naming Ghostty or kitty, or `KITTY_WINDOW_ID` or `GHOSTTY_RESOURCES_DIR` set, names one. Another terminal is named by `TERM_PROGRAM` (`Apple_Terminal`, `iTerm.app`, `vscode`, `WezTerm`, `WarpTerminal`, `Hyper`, `Tabby`), `LC_TERMINAL=iTerm2`, `WEZTERM_PANE`, `KONSOLE_VERSION`, `VTE_VERSION`, `WT_SESSION`, `ALACRITTY_WINDOW_ID`, `TERMINAL_EMULATOR=JetBrains-JediTerm`, or a `TERM` of `linux`, `vt100`, `vt220`, `dumb`, `alacritty`, `foot`, `wezterm`, `cygwin`, `rxvt*`, `eterm*`, `konsole*` or `putty*`. GNU screen (`STY` set, or a `TERM` of `screen*` outside tmux) takes escapes of this kind as commands of its own and is never written to.

A terminal the environment names as another one is not asked anything, and nothing is written to it: its images are half blocks at once. A terminal that names nothing is asked, and drawn on once it confirmed a way to read and named itself Ghostty or kitty.

### When images are drawn as half blocks

Text mode is chosen, whatever else is true, when the terminal is another one (at once, or as soon as its XTVERSION answer names it), when it refuses all three questions, when 1.5 seconds pass and no question was confirmed, or when a question was confirmed and the terminal had still not named itself by then.

Inside tmux, nothing at all back while tmux names every terminal Ghostty or kitty is a question lost on its way, not a terminal without pictures: direct transmission until it is answered (see [Inside tmux](#asking-the-terminal-through-tmux)). An answer that comes after the limit still counts: text mode becomes pictures when the terminal then confirms a way, so a slow link shows half blocks for a moment and the pictures once its answers arrive.

Neovim 0.11 hands the editor no answer to an escape of this kind, so there the first two questions are confirmed by the terminal reading the object or the file, and the direct one is taken at the limit when neither was read and the terminal is Ghostty or kitty. A terminal that attaches later (`:detach` and `nvim --remote-ui` from another window) is asked again. `:checkhealth jupynvim` and `:JupynvimRenderStats` say whether pictures are drawn, the medium, the name taken for the terminal and why, and a `User JupynvimGraphics` event (data: `graphics`, `medium`) fires whenever that changes.

### Names of the shared files

Shared-memory objects are named `/jnv<pid>_<n>` and files `tty-graphics-protocol-jnv<pid>_<n>`, with the process id and a counter written in hex. Both are private to you (mode 0600) and removed by the terminal when it has read them. One it has not read within 10 seconds goes too, and so does every one when Neovim exits.

### Large images over a slow connection

A large direct upload goes in paced pieces, so that it does not hold back what you type. On Neovim 0.12 the stream is cut after the end of a chunk, and each piece is followed by a status request that the terminal answers once it has read the piece; the next piece goes when the answer comes. What is written and not yet read starts at 64 KB, doubles when an answer comes within 100 ms and halves when one takes over 200 ms (between 64 KB and 2 MB), so keys typed during a 2 MB upload over a 1 MB/s link are echoed about a tenth of a second after the same typing with no upload, where one write would hold every key back for as long as the link needs for the whole picture.

Inside tmux 3.2 or later the request is passed through, so that the terminal answers it and not tmux (measured on tmux 3.2a, 3.3a and 3.5a; an earlier tmux is asked with the plain request, which tmux answers itself, so there the pieces are paced by tmux's reading and not by the terminal's), and one follows the last piece of each round, what the window takes at once, rather than every piece: tmux hands the answer to whichever pane has the focus when it comes, so a focus that moves to another pane hands that pane at most one. The request then in flight counts as lost, and the upload goes on with the plain request until the editor's pane has the focus again.

Nothing else is written between the first chunk of a picture and its last: what is asked meanwhile waits behind it, and an upload that is cut off (Neovim quits, is suspended or is detached, the tmux pane is hidden, or the image is freed) is closed in the terminal and sent whole again later. Neovim 0.11 writes such an upload in pieces of 16 KB, one for each turn of its main loop.

### What the terminal keeps

An image is uploaded once and kept by the terminal, so scrolling, folding and splitting windows move text, not pixels. A hidden output (`<leader>nO`) keeps its pictures in the terminal as far ones (an animation among them stops), so showing it again sends nothing unless they were freed meanwhile. With `image_renderer = "kitty"` outside tmux, which places each picture at a screen position where it would stay, a hidden output frees its pictures, and showing it again uploads them again. jupynvim uploads an image when its cell is in a window or within a window's height of one, and keeps under 80 % of the terminal's memory (`image_memory_mb`, about 320 MB for Ghostty and kitty): above that it frees the images farthest from the windows first, never one in view, and uploads them again when their cell comes back. The images in view are prepared and sent before any near one.

A terminal that attaches later (`:detach` and `nvim --remote-ui` from another window) and a change of the terminal's cell size (a font size change) each upload the images in view again, then the ones near a window, and none of the far ones until they come near; a resize or the focus coming back that leaves the cell and the size of every image as it was sends nothing.

## Text mode

`image_renderer = "text"` draws an image as half blocks, the picture's two pixels of each cell as the block's foreground and background, over the editor's background. It keeps both pixels of every cell: in their exact colours while Neovim has highlight groups for them, in 16 steps a channel beyond that, and, for a cell Neovim has no highlight group left for (a session close to Neovim's 20,000 groups), as a block character without colour, the shape the cell holds (an edge, a line) or its tone (a shade or a full block). An animation shows its first frame. The renderer is chosen on its own on a terminal other than kitty and Ghostty (WezTerm, mosh, a plain xterm, GNU screen), and on one that gives no answer to the [questions above](#how-an-image-reaches-the-terminal) within 1.5 seconds. With `image_renderer = "text"` the terminal is not asked anything at all. `"chafa"` is the old name of `"text"`, still accepted.

## SVG

An SVG is drawn as a browser draws it, in the colour scheme's side: dark when the canvas jupynvim draws on is dark (the colorscheme's background, with a luminance under 0.179; without one, the `background` option), so `prefers-color-scheme`, `light-dark()` and `color-scheme` in the file take their dark side, and light otherwise. A change of colour scheme draws it again. A file that takes more than 9 seconds or 768 MB to draw, or has more elements or nesting than the limits allow, shows one line that says so.

SVG text uses the faces a browser on the machine would: the system's on macOS, the answers of fontconfig on Linux. Where the machine has no sans, serif or monospace face the library's own are used (Noto Sans, Noto Sans Mono and Liberation Serif, which has the metrics of Times New Roman), and Noto Sans for Arabic and Hebrew ships with it too. Text in a script no face of the machine or of these has (Chinese, Japanese, Korean, emoji and the Indic, South East Asian, Georgian, Armenian and Ethiopic scripts) is drawn as boxes until its face is fetched. With `fetch_fonts = true`, the default, jupynvim downloads the face the first time an SVG needs it (one file of 18 KB to 16 MB, fetched with `curl`, checked against a SHA-256 pinned in the plugin and kept in `stdpath("data")/jupynvim/fonts`); with `false` it downloads nothing. `:checkhealth jupynvim` lists what was fetched and why a fetch failed.

## Opening a notebook full of plots

A notebook with many images opens about as fast as one without. The backend sends each image of an output as a stand-in, its size and a reference, in place of its bytes; the editor lays the cells out at once, and asks for an image's bytes when its cell is in or near a window, one request at a time. It lays out at the cell size and scale it remembers, or 10 by 20 pixels and 1 the first time ever, and draws the images again when the terminal's own answer differs. The notebook on disk and `:w` are unchanged: a saved notebook holds every image, and `:JupynvimSaveImage` fetches the bytes of one that was not yet needed. A backend that predates stand-ins sends the bytes at once, as before.

## Inside tmux

Images need tmux's `allow-passthrough` option, as [Images](images.md#in-tmux) says.

Without this, image cells render as blank space because tmux drops the Kitty graphics escapes. jupynvim reads the option and does not wait for that to show: with `allow-passthrough` off its images are text (half blocks) at once, and it says so once per Neovim session. The message line shows the form that fits the screen, `jupynvim: images show as text until tmux allow-passthrough is on: run tmux set -g allow-passthrough on` on a wide one and `jupynvim: images show as text until tmux allow-passthrough is on` on an 80-column one, with no prompt to dismiss. With Neovim's own `vim.notify`, `:messages` holds the whole line, `jupynvim: tmux passes no images to the terminal (allow-passthrough is off), so they show as text. Add "set -g allow-passthrough on" to your tmux.conf, or run: tmux set -g allow-passthrough on`. A notification plugin that replaces `vim.notify` (noice.nvim, snacks.notifier, nvim-notify) gets only the form that fits, and the whole line is in `lua.log`. Running that command is enough: while the option is off jupynvim asks tmux again every 3 seconds, and the images appear as pixels within 5 seconds of it being on. Set `JUPYNVIM_DISABLE_TMUX_PASSTHROUGH=1` if you have `TMUX` set but are not actually inside a multiplexer.

### Windows and panes that aren't shown

tmux passes an image to the terminal only while it shows the pane, and a terminal that attaches later was never sent what the others got. jupynvim asks tmux about the pane (one `tmux` process, at most five a second) and:

- writes nothing for a pane tmux does not show, and sends what is on screen when it is shown again: its window is not the current one, a sibling pane is zoomed over it, or it is in copy mode (a popup over it changes nothing). With `allow-passthrough all` tmux passes the images of a window that is not shown, so only copy mode holds them;
- sends what is on screen again when a client it has not seen before shows the pane: `tmux attach` from another terminal (or the same one), a second terminal, or `switch-client` back into the session. The terminal is asked again what it is and how it reads images, and its name (the client's terminal name, `ghostty` or `kitty`) is how jupynvim knows it draws images inside tmux. While two or more clients show the pane, images go through the terminal's stream (direct transmission) instead of shared memory or a file, since the first terminal to read such an object removes it for the other.

### Asking the terminal through tmux

Which medium the terminal reads is asked of it, and tmux hands the terminal's answers to the pane that has the focus, not to the pane that asked. While another pane of the editor's window has the focus (a split beside it, for one), the terminal is asked nothing, because tmux would hand its answers to that pane. Images go by direct transmission when tmux names the terminal Ghostty or kitty, and as text otherwise. The question follows when the editor's pane gets the focus. Where images went by direct transmission, only the medium of later images changes: nothing is drawn or sent again. Where they were text and the terminal confirms a way, they turn to pixels and every notebook is drawn again.

tmux can also lose the question on its way: it drops what a pane wrote for a terminal that reads slowly and redraws that terminal from the screen. So when nothing at all comes back within 1.5 seconds and tmux names every terminal Ghostty or kitty, images go by direct transmission and the question is asked again a few times (and whenever the editor's pane gets the focus back); a terminal tmux does not name as one of those gets text.

### The entries in tmux's hooks

A hook is a command tmux runs when something happens, such as a terminal attaching.

To hear of these changes without polling, jupynvim adds one entry to each of the global tmux hooks `client-attached`, `client-detached`, `client-session-changed`, `session-window-changed`, `window-layout-changed`, `pane-mode-changed` and `window-pane-changed`, the first time an image is asked for. The entry (`run-shell -b "kill -WINCH <pid> ..."`, with the Neovim process id in a trailing `: jupynvim-<pid>`) sends this Neovim a window-change signal, and it is appended after your own entries and leaves them alone. All of them are removed when Neovim exits (`tmux show-hooks -g` and `tmux show-hooks -gw` list them while it runs); an entry left by a Neovim that was killed is removed by the next one. A session with hook tables of its own for one of these gets the entry there too.

tmux redraws every terminal after a hook is set, and while that redraw waits for a terminal that reads slowly, tmux passes none of the pane's images to it: the text is redrawn afterwards, and the pictures written meanwhile are lost. So the hooks go in before anything is drawn, and the first image is sent once a small request written after them is seen to reach the terminal (answered, or a shared-memory object it read). When none is seen in time, the first image goes anyway: after 8 seconds when an answer can come and tmux names every terminal Ghostty or kitty, which answer once they read the request, and after 0.3 seconds otherwise, as on Neovim 0.11 or while another pane has the focus, where no answer reaches the editor. The request is repeated for up to 15 seconds, and when one is seen after an earlier one was not, the images sent since are sent again.

`:checkhealth jupynvim` shows the option, the hooks, whether tmux shows the pane and whether the editor's pane has the focus.

### Direct placement in tmux

jupynvim auto-switches `image_renderer = "kitty"` to `"placeholder"` inside tmux because direct placement places at fixed screen coords and doesn't auto-clean. Set `JUPYNVIM_FORCE_KITTY_IN_TMUX=1` to override.

## Animated images

Every frame of an animation goes to the terminal once, and playing it is one colour change per frame. So nothing is sent while it plays, and it costs nothing while it's out of view.

Ghostty 1.3 doesn't implement the Kitty animation protocol, so jupynvim plays an animated image (GIF, APNG, animated WebP) itself. In swap mode, which is the one an animation plays in unless it is too big (see replace mode below), every distinct frame is uploaded once, as an image of its own, and each tick sets the colour of one highlight group to the id of the frame that is due, which moves the placeholder cells to that frame. A tick is one highlight change: no image bytes, no text changed, no render. So nothing is sent while the animation plays, typing waits behind no frames, and Neovim 0.11 keeps the animation's rate while the screen redraws nonstop (scrolling, typing). Frames follow the animation's own clock: each one shows for its delay, counted from when the animation started (a delay of 10 ms or less plays at 100 ms, as browsers do), so a late tick never slows the animation down. An animation out of view runs no timer and sends nothing; it picks up where its clock is when it comes back. The price is the terminal's image memory, one image per distinct frame: frames that repeat share one.

### Replace mode

Replace mode plays an animation by sending each frame as it comes due, replacing the one before. jupynvim uses it when the frames would not fit in the terminal's image memory (the memory, less the other images in view and 16 MB; `image_memory_mb` sets it), and with `image_renderer = "kitty"`, where there is no placeholder cell to recolour. It is cheap and works everywhere, but consumes a small amount of CPU while playing. A GIF in replace mode scrolled out of view sends nothing. On Neovim 0.12, when the terminal reads frames slower than a GIF plays (a slow link, a large animation), frames are skipped instead of queued, so what you type waits behind at most 64 KB of frames, or one frame when a frame is larger: about a second on a 60 KB/s link, a fifth of a second for 115 KB frames on a 600 KB/s one (`:JupynvimPauseAnimations` stops it); with two terminals attached (`nvim --remote-ui`), the slower one sets the pace.

### Over a slow connection

What goes direct (every frame in replace mode, and every upload on a link whose terminal reads neither shared memory nor files, as over ssh) goes out only as fast as the terminal confirms reading it, so over a link with a long round trip a GIF plays slower than its own rate: at most 64 KB of frames, or one frame, per round trip. With several GIFs in view they share that, and the one that has waited longest goes first, so a slow GIF is not held back by a fast one.

When Neovim starts, or a terminal attaches, leaves or resumes, the first frame or upload waits until the terminal has answered a version query (XTVERSION), which Ghostty, kitty, WezTerm and tmux 3.2 or newer answer, so the terminal's answers to Neovim's own queries are not taken for the frames'. Inside tmux before 3.2, which does not answer it (jupynvim asks the running tmux for its version once), the query is skipped and the first GIF starts at once; any other terminal that does not answer it starts the first GIF after 30 s, once per session. If a query's answer only comes later (a very slow link), the query is used again from then on.

Quitting, suspending or detaching waits for the frames still on their way to the terminal, as long as the link has been seen to need, up to a bound, so none of the terminal's answers reaches your shell. Nothing is sent while no terminal shows Neovim (suspended with CTRL-Z, or after `:detach`); what changed meanwhile is sent when one does again. On Neovim 0.11 images go to the terminal Neovim was started in: after `:detach`, `nvim --remote-ui` run in that terminal shows them again, and one run in another terminal shows none (on Neovim 0.12 new images and GIF frames go to every terminal UI on the same side of tmux as the one Neovim started in: tmux wraps the escapes, so a terminal attached from outside tmux to an editor started inside it, or the other way round, shows none).

### Neovim 0.11

On Neovim 0.11 an image write can land inside one of Neovim's own screen updates while the terminal is busy, or a screen update inside an image write. That leaves garbled text on screen (a stray `66:97m`, a broken cell border, or rows of image data printed as text) until you pause the GIF with `:JupynvimPauseAnimations` (run it again to resume) and then run `:mode` (or press `<C-l>` with its default mapping), which clears and redraws the screen; `:redraw!` does not, and a redraw while the GIF still plays can garble the screen again.

jupynvim holds a replace-mode GIF's frames back while Neovim redraws the screen (scrolling, typing) and sends the frame its clock is at once the screen has been still for 150 ms, or after a second at the latest, so it is rare; a redraw that starts while an image is being written (a GIF frame, a new plot) can still do it. A swap-mode animation sends no frames, so it causes none of it, and `:JupynvimPauseAnimations` stops the replace-mode frames that cause most of the rest. jupynvim keeps image writes few there: nothing for GIFs out of view, GIF frames only between screen redraws, and a refresh of the visible images at most once a second, once you stop typing. Neovim 0.12 writes images in order with the screen and does not have this problem.

## Without the library

A PNG shows, sized from its header and sent as the PNG it is; an APNG shows its first frame. A JPEG, GIF, WebP, BMP or SVG shows one line in place of the picture, which names its type: `[jpeg image: needs libjupynvim, see :checkhealth jupynvim]` for a JPEG and `[svg+xml image: needs libjupynvim, see :checkhealth jupynvim]` for an SVG. In text mode every image, a PNG too, shows that line.

A Neovim built without LuaJIT, or one linked against musl as on Alpine Linux, can't load the library's prebuilt. jupynvim runs without it there, with PNG images only.
