# Configuration

You pass options to `setup()`. All of them are optional, so only write down the ones you want to change:

```lua
require("jupynvim").setup({
  max_output_lines = 100,
})
```

With lazy.nvim, put the same options in `opts = { ... }` instead.

## Every option

These are all options with their defaults. Words that need explaining are explained below the block.

```lua
require("jupynvim").setup({
  -- KERNELS

  -- Run Python notebooks with the environment found next to the notebook or
  -- in a folder above it: .venv, venv or env, else a Pixi project's default
  -- one. It is used when ipykernel is installed in it. false uses only the
  -- kernels that `jupyter kernelspec list` shows.
  auto_venv = true,

  -- OUTPUTS

  -- How many lines of an output to show. A longer one shows its first 500
  -- lines and its last 5. The file always keeps every line. 0 shows all.
  max_output_lines = 500,

  -- IMAGES

  -- How images are drawn.
  --   "placeholder"  real images that move with the text
  --   "text"         colored blocks, used on its own where a terminal can't
  --                  show real images
  --   "kitty"        real images at a fixed place on the screen
  image_renderer = "placeholder",

  -- The most screen lines and columns an image may take. nil sets no limit,
  -- so an image is only made smaller when the window is too narrow for it.
  image_rows = nil,
  image_cols = nil,

  -- How much to enlarge images for sharp displays. 2 means that every point
  -- of an image covers two pixels in each direction. "auto" finds the right
  -- value on macOS and uses 1 elsewhere.
  image_scale = "auto",

  -- How much memory your terminal has for images, in MB. nil uses the
  -- terminal's own default, 320 for Ghostty and kitty. jupynvim stays below
  -- 80 % of it.
  image_memory_mb = nil,

  -- Download a font when an SVG has text that no font on your computer can
  -- show, such as Chinese or emoji.
  fetch_fonts = true,

  -- KEYS

  -- Your own keys. A string is another key, a table also sets the modes, and
  -- false removes the key. The names are in the README's keymaps table.
  keymaps = {
    -- run_all = "<leader>ra",
    -- run_stay = { lhs = "<C-s>", mode = { "n", "i" } },
    -- run_stay = { desc = "Run and stay" },
    -- move_up = false,
  },

  -- Turn off every default key, so that only the ones in `keymaps` above are
  -- set. The keys of command mode stay.
  disable_default_keymaps = false,

  -- Let a smooth scrolling plugin such as snacks.scroll animate notebooks.
  smooth_scroll = false,

  -- COLORS

  -- Replace single colors, for example { fill = "#1c1f31" }. All names are in
  -- the colors guide, and :JupynvimPalette lists them.
  palette = {},

  -- LANGUAGE SERVERS

  -- Servers to keep out of notebooks, by name, for example { "ruff" }. They
  -- still work in your other files.
  lsp_blocklist = {},

  -- How long a Julia or R language server waits, in milliseconds, for the
  -- kernel to say which packages it uses. Raise it when Julia or R is slow to
  -- start, as on a network drive.
  lsp_env_timeout_ms = 10000,

  -- REMOTE COMPUTERS

  -- Computers to open notebooks on. The name is yours to choose. The remote
  -- guide explains every setting.
  remote = {
    -- cluster = {
    --   host = "user@cluster.example.edu",  -- or a Host from ~/.ssh/config
    -- },
  },

  -- Keys that act on the remote while you are connected, and do what they
  -- always did when you aren't. Use {} to leave a key alone.
  explorer_keys = { "<leader>e" },             -- files of the current project
  explorer_cwd_keys = { "<leader>E" },         -- files of the current folder
  terminal_keys = { "<c-/>", "<c-_>" },        -- terminal at the bottom
  terminal_right_keys = { "<leader>tr" },      -- second terminal on the right
  pick_keys = {
    files = { "<leader>ff", "<leader><space>" },  -- find a file
    grep  = { "<leader>/", "<leader>sg" },        -- search in files
  },

  -- The size of those terminals, and the keys that change it.
  terminal = {
    resize_step = 3,
    bottom_height = 9,     -- lines
    side_width = nil,      -- columns, nil is about 40 % of the screen
    resize_keys_normal = { taller = "K", shorter = "J", broader = "H", narrower = "L" },
    resize_keys = { taller = "<C-Up>", shorter = "<C-Down>", broader = "<C-Left>", narrower = "<C-Right>" },
  },

  -- How the top folder of a remote project is recognized. A name in `vcs`
  -- wins over one in `build`.
  root_markers = {
    vcs   = { ".git", ".hg", ".svn" },
    build = { "pyproject.toml", "setup.py", "package.json", "Cargo.toml", "go.mod" },
  },

  -- THE HELPER PROGRAMS

  -- Download the helpers when they are missing or out of date. With false,
  -- only :JupynvimInstall does, and nothing is copied to a remote.
  auto_install = true,

  -- Use a backend (jupynvim-core) that you built yourself. nil finds the one
  -- that was installed with the plugin.
  core_path = nil,

  -- The library (libjupynvim). Without it, only PNG images show and colors
  -- don't follow your colorscheme.
  native = {
    enabled = true,
    path = nil,       -- a library you built yourself
    workers = 0,      -- how many threads it uses, 1 to 64. 0 picks for you
  },

  -- The browser that draws web pages in outputs. The web pages guide explains
  -- every setting. web = false turns it off.
  web = {
    enabled = true,
    engine = "auto",
    path = nil,
    chrome = nil,
    idle_exit = 600,
    cache_mb = 96,
    max_fps = 30,
    network = false,
    render_views = 2,
    sandbox = true,
  },

  -- How much to write to the log files: "trace", "debug", "info", "warn" or
  -- "error".
  log_level = "info",
})
```

The **helpers** are three programs that come with jupynvim and do the heavy work. The **backend** reads notebooks and talks to kernels, the **library** draws images and works out colors, and the **web helper** draws outputs that need a browser. [Installation](installation.md#the-parts-of-jupynvim) says more about them.

Guides for single topics: [keys](../README.md#keymaps), [images](images.md), [colors](colors.md), [language servers](language-servers.md), [remote computers](remote.md), [web pages in outputs](web-engine.md).

## How a changed key behaves

`run_advance` and `run_stay` work while you type as well. If you move one of them to a key that starts with a normal character, such as a space used as `<leader>`, it works only in normal mode. Otherwise Neovim would pause each time you type that character. Set `mode` yourself to decide otherwise.

`desc` on its own changes only the description shown by plugins such as which-key, without moving the key.

If a key or a mode in `keymaps` isn't valid, jupynvim warns you and uses the default. With `disable_default_keymaps = true` that action gets no key.

## Environment variables

An environment variable is set outside Neovim, for example in your shell. You rarely need these.

| Variable | What it does |
|---|---|
| `JUPYNVIM_NATIVE` | `off` turns the library off. A file path uses that library, even when the option says otherwise |
| `JUPYNVIM_WEB` | `off` turns the browser off. A file path uses that web helper |
| `JUPYNVIM_WEB_ENGINE` | Replaces the `web.engine` option |
| `JUPYNVIM_CHROME` | The Chrome to try first |
| `JUPYNVIM_CHROME_BASE` | Where `:JupynvimWeb install` downloads Chrome from, when you host a copy. See [Web pages in outputs](web-engine.md#environment-variables-and-logs) |
| `JUPYNVIM_RELEASE_BASE` | Where jupynvim's own downloads come from, when you host a copy. See [Installation](installation.md#computers-that-cant-reach-github) |
| `JUPYNVIM_LOG` | How much the backend writes to its log, for example `debug` |
| `JUPYNVIM_LOG_DIR` | The folder for the backend's log |
| `JUPYNVIM_WEB_LOG` | How much the web helper writes to its log, for example `debug` |
| `JUPYNVIM_RUNTIME_DIR` | The folder for the files that connect jupynvim to its kernels. See [Logs and other files](logs-and-files.md#kernel-files) |
| `JUPYNVIM_DISABLE_TMUX_PASSTHROUGH` | Set it to `1` when `TMUX` is set but you aren't in tmux |
| `JUPYNVIM_FORCE_KITTY_IN_TMUX` | Set it to `1` to keep `image_renderer = "kitty"` inside tmux, where `"placeholder"` is used instead |
