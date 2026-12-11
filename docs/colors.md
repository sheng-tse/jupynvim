# Colors

jupynvim takes its colors from your colorscheme, so a notebook looks like the rest of your editor. You don't have to set anything.

## Change a color

Every color has a name. `:JupynvimPalette` lists the names, the colors in use, and where each one comes from. To change one, set it in `palette`:

```lua
require("jupynvim").setup({
  palette = {
    fill = "#313244",      -- the background of a code cell
    canvas = "#1e1e2e",    -- the background behind everything
  },
})
```

The names you can set: `canvas`, `text`, `text_muted`, `comment`, `fill`, `lifted`, `edge`, `track`, `thumb`, `accent`, `heading_h1_h3`, `heading_h4_h5`, `heading_h6`, `math`, `link`, `inline_code_fg`, `inline_code_bg`, `task_checked`, `task_unchecked`, `alert_note`, `alert_tip`, `alert_important`, `alert_warning`, `alert_caution`, `ok`, `info`, `warn`, `error`, `selection_border_command`, `selection_border_edit`, `selected_bg`, `mark_bg`, `kbd_bg`, `kbd_border`, and `quote_bar`.

## If the background looks wrong

Some colorschemes are transparent, which means they leave the background to your terminal. jupynvim then asks the terminal for its background color. A few setups give no answer, for example mosh. In that case, set `canvas` yourself as shown above.

`:checkhealth jupynvim` says which background is in use and where it came from.

## Colors in outputs

Python tracebacks, Julia's `printstyled`, R's cli package and tools such as rich and tqdm color their output. jupynvim shows those colors, along with bold, dim, italic, underlined, struck-through and reversed text. The 16 basic colors are the ones your terminal uses.

To change one of the 16, set its highlight group, `JupynvimAnsi0` to `JupynvimAnsi15`. This makes red something else:

```vim
:hi JupynvimAnsi1 guifg=#ff5555
```

A colorscheme that clears highlights removes this too, so put it in a `ColorScheme` autocommand if you switch colorschemes.

## How the colors are chosen

The rest of this page is reference. The **library** in it is `libjupynvim`, the part of jupynvim that Neovim loads into itself. A **token** is one of the 35 named colors above. An **escape code** is a run of characters that a program prints to change the color or the cursor instead of showing text. **OSC 11** and **OSC 4** are the escape codes with which a program asks the terminal for its background and for one of its 16 colors.

For each token, jupynvim uses the first of these that has a color:

1. Your `palette` setting.
2. The colorscheme's Neovim highlight groups (`Normal`, `Comment`, `@markup.heading`, `DiagnosticError`, and the like).
3. The colors of the colorscheme's VS Code port, when it is a known one. A port is found by the colorscheme's name. These names have one whatever `background` says: `tokyonight-storm`, `tokyonight-night`, `catppuccin-mocha`, `catppuccin-latte`, `dracula`, `nord`, `kanagawa-wave`, `github_dark`, `github_dark_default`, `github_light`, `github_light_default`, `onedark_vivid`, `onedark_dark`, `rose-pine-main` and `rose-pine-dawn`. With a dark `background`, `onedark`, `kanagawa` and `vscode` (VS Code's Dark+) have one. In the light or dark kind that `background` says, `gruvbox`, `rose-pine`, `everforest` and `solarized` have one. Any other name or variant (`tokyonight-moon`, `catppuccin-frappe`, `kanagawa-dragon`, and so on) has no port and takes the other three steps.
4. VS Code's own defaults for a dark or a light theme.

Then a few rules keep the result readable on any background. A translucent color is flattened over the real background, as VS Code does. A fill too close to the background is moved until it shows. A text color below 4.5:1 contrast with its background is made darker or lighter until it reads.

### The background

The background everything is drawn on is `Normal`'s. When the colorscheme leaves `Normal` transparent, it is the terminal's own background, which jupynvim asks the terminal for (OSC 11) once Neovim has started, and reads whenever the terminal tells it (a terminal that reports a change of theme makes Neovim ask again, and jupynvim reads the answer).

A terminal chain that reports no change (tmux 3.5, for one) tells nobody, so jupynvim asks again each time `background` changes: that is when a changed terminal shows, and until then the color from the last answer is the one in use. Neovim sets `background` from every answer the terminal gives, and jupynvim does not let its own questions do that: nothing is asked before Neovim has started, so that a `background` you set in your config stays, and while a question is in flight (the first one, right after start-up, included) Neovim's handler is out of the way; any answer that is not the answer to jupynvim's question still reaches it. So a `background` you chose that the terminal does not share, in your config or right after Neovim has started, for example a light colorscheme in a dark terminal, is left as it is.

The question asked at start-up does not redraw the screen, nor does any question while messages wait for Enter, so the messages of the start-up (a plugin that failed to load, a warning) show as they do without jupynvim. An opaque colorscheme never needs the terminal's color, and nothing is asked then. Where the terminal does not answer, for example over mosh, set the `canvas` yourself as shown above.

The palette is derived again when you change the colorscheme or `background`. `:JupynvimPalette` lists every token, its color, and where it came from, and `:checkhealth jupynvim` reports the colorscheme, the background, where the canvas came from, and any setting that was ignored. The palette needs the library; without it, colors stay as they are.

### The terminal's 16 colors

Kernels color their output with escape codes: IPython tracebacks, `printstyled` in Julia, the cli package in R, rich and tqdm in Python. jupynvim draws those colors and removes every other escape sequence (cursor movements, window titles, hyperlinks), so no `^[` shows. Bold does not turn a color into its bright form. A backspace takes the character before it, which is what a spinner or a counter means by it, and other control characters such as a bell are removed, so `!pip install` and `!7z` read as they do in a terminal.

The 16 colors (0 to 7 and their bright forms 8 to 15) are your terminal's own, so an output looks as it does in the terminal. For each of the 16, the first of these that has a color is used:

1. Your own definition of the group: `:hi JupynvimAnsi1 guifg=#ff5555` sets color 1 (red), and the outputs on screen follow at once; the groups are `JupynvimAnsi0` to `JupynvimAnsi15`. A colorscheme that clears highlights clears this one too, so set it in a `ColorScheme` autocommand if you change colorschemes. Without `termguicolors` the outputs take the nearest terminal color, or the `ctermfg` you set.
2. The terminal's answer to OSC 4. jupynvim asks for each of the 16 colors once Neovim has started, and only with `termguicolors` on, in a terminal UI. A terminal that does not answer a question within 200 ms leaves that color to the next step. Inside tmux, tmux answers only for the colors set with its `pane-colours` option.
3. The colorscheme's terminal colors (`g:terminal_color_0` to `g:terminal_color_15`).
4. VS Code's default terminal colors for a dark or a light background.

Colors 16 to 255 are the standard 256-color values, and 24-bit colors are drawn as they are. Without `termguicolors`, the terminal draws the 16 colors itself, the other colors come out as the nearest color the terminal has, and dim is not shown. Output colors need the library; without it the escape codes are removed and the text is plain.

Past about a thousand distinct 24-bit colors in a session, further colors in outputs are drawn with the nearest of 512.
