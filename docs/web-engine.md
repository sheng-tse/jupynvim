# Web pages in outputs

Some outputs are really small web pages, for example HTML with its own styling, or a diagram drawn by JavaScript. Only a browser can draw those correctly. jupynvim runs one in the background, without a window, and shows you the picture it makes.

Most people never have to think about this. On a Mac it uses the browser engine that comes with the system. On Linux it uses one you have installed.

## Do I have a browser it can use?

Run `:checkhealth jupynvim`. It lists every browser it looked for and says whether each one works here. These do:

| Your computer | What is used |
|---|---|
| macOS | WebKit, the engine behind Safari. It is always there |
| Linux with a desktop | WebKitGTK, the same engine for Linux |
| Linux without a desktop, such as a server | WPE WebKit, a version for computers without a screen |
| Any of them | Chrome, Chromium, Edge or Brave, if one is installed |

If none works, run `:JupynvimWeb install`. It downloads a Chrome without a window, about 100 to 130 MB, for jupynvim alone. jupynvim never downloads a browser unless you run that command.

## Is it safe?

A notebook can contain HTML from anyone, so pages are kept apart from the rest of your computer:

- A page that is drawn once, as a still picture, has no access to the network. `web = { network = true }` allows it. A page that keeps running may load what it needs from the network.
- On Linux, pages run in the browser's **sandbox**, which keeps a malicious page from touching your files. Some systems don't allow a sandbox, mostly containers and clusters. `web = { sandbox = false }` draws without it. Only do that for notebooks you trust.

## Turn it off

```lua
require("jupynvim").setup({ web = false })
```

## Options

```lua
require("jupynvim").setup({
  web = {
    enabled = true,     -- false (or web = false) never starts the helper
    engine = "auto",    -- the system WebKit, else Chrome; "webkit" or "chrome" asks for one only
    path = nil,         -- a jupynvim-web of your own instead of the plugin's
    chrome = nil,       -- a Chrome, Chromium, Edge or Brave (or a list) to try first
    idle_exit = 600,    -- seconds with nothing to do before the helper stops (0: never)
    cache_mb = 96,      -- rendered frames kept in memory
    max_fps = 30,       -- frames a second a live view sends (1 to 240)
    network = false,    -- true lets static renders load from the network
    render_views = 2,   -- pages rendered at once (1 to 8)
    sandbox = true,     -- Linux: render inside the browser's sandbox
  },
})
```

`:JupynvimWeb status` shows what it is doing, and `:JupynvimWeb stop` stops it until it is needed again.

## Reference

The **engine** below is the browser that draws a page. The **helper** is `jupynvim-web`, the small program that drives it. To **render** is to draw a page into a picture, and a rendered picture is a **frame**. A **live view** is a page that keeps running, takes your mouse and keys, and sends a new frame when something on it changes. A drop-down list in a live view opens inside the page.

### How it runs

The engine runs in a small helper process, `jupynvim-web`, next to `jupynvim-core`. Nothing starts with Neovim: the helper starts on the first render that needs it, serves every render and live view of the session from that one process, sends nothing while nothing changes, and stops after `web.idle_exit` seconds with nothing to do. The same render again is answered from the frame cache without the helper. Typing never waits for it.

### Which browser is used

Which engine draws, by platform:

- macOS: the system WebKit (WKWebView); nothing to download. The helper runs in the background only: no window, no Dock icon, no menu on your screen, and it never takes focus.
- Linux with a display: WebKitGTK (`libwebkit2gtk-4.1`, or 4.0). It draws through X11, or on a Wayland session without XWayland on a display of its own (it never connects to your compositor). An X display forwarded over ssh (`ssh -X`, `DISPLAY=localhost:10.0`) is not used either: there WebKitGTK draws on a display of its own too, so no frame crosses the ssh connection.
- Linux without a display (ssh, containers): WPE WebKit 2.36 or newer (`libwpewebkit-2.0`, 1.1 or 1.0) with WPEBackend-fdo 1.8 or newer, as on Debian 12 and 13 and Ubuntu 22.04.
- Anywhere: Chrome, Chromium, Edge or Brave when installed, headless.
- Where none of these runs (Linux or macOS), `:JupynvimWeb install` fetches Google's headless Chrome (`chrome-headless-shell`, a pinned version, a download of about 100 to 130 MB with `curl`) into `stdpath("data")/jupynvim` and checks its SHA-256 before anything unpacks or runs it. Until then a render fails at once instead of waiting, `:JupynvimWeb status` and `:checkhealth jupynvim` say why, and the first render of a session says it once in the message line, naming `:JupynvimWeb install`. On a message line too narrow for it, as below 78 columns with Neovim's default 'showcmd' and 'ruler', it says `jupynvim: see :checkhealth jupynvim` instead.

### Screen resolution and the network

Pages see the terminal's real device pixel ratio, so canvases and text stay sharp on HiDPI screens and a page's `devicePixelRatio` is the one you see.

Static renders have no network access; set `web.network = true` to allow it. A page without the network (every static render) makes no request and no DNS lookup, on every engine. Live views may load what their page needs, unless they are opened without the network.

Chrome (Google Chrome, Chromium or the headless shell) runs with its own network features off (sign-in, component downloads, form autofill queries, Safe Browsing lookups, network time, preloading): only the pages' own requests use the network. It downloads no spelling dictionary either, so where Chrome brings its own spelling checker (Linux), text boxes are not spell-checked. Google's update server (update.googleapis.com), which Google Chrome reports to as it ends, resolves to nothing in the engine's Chrome, so no page reaches that server either.

### Checking that it works here

On Linux, before the helper first uses WebKitGTK or WPE, it starts that engine once in a child process to check that it runs on this host, its browser sandbox included, and keeps the verdict while it runs. An engine that cannot run here is then a reason in `:checkhealth jupynvim`, never a crash, and the next engine is tried.

Pages render inside the browser's sandbox on Linux. Some hosts forbid it (containers without user namespaces, some cluster nodes); there the reason says the sandbox cannot start and names `web.sandbox = false`, which renders without it. Set it only for notebooks you trust: with it off, a browser engine exploit in a notebook's HTML would run as you, without the browser's isolation. jupynvim never turns the sandbox off by itself.

### Environment variables and logs

In the environment, `JUPYNVIM_WEB=off` turns the engine off, `JUPYNVIM_WEB=<file>` runs that helper, `JUPYNVIM_WEB_ENGINE` overrides `engine`, `JUPYNVIM_CHROME` names the first Chrome to try, and `JUPYNVIM_CHROME_BASE` points `:JupynvimWeb install` at a mirror laid out as Google's (`<base>/<version>/<platform>/chrome-headless-shell-<platform>.zip`, an `https://` mirror or a `file://` directory); the pinned SHA-256 is checked the same way, and any other scheme downloads nothing.

`:JupynvimWeb status` shows the engine's state in one line (which engine, its pid, the frame cache), `:JupynvimWeb stop` stops the helper (the next render starts it again), and `:JupynvimWeb install` fetches headless Chrome as above. `:checkhealth jupynvim` lists every engine with whether it runs here and why not. The helper logs to `stdpath("cache")/jupynvim/web.log`; `JUPYNVIM_WEB_LOG=debug` logs more.
