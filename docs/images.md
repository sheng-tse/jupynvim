# Images

Plots and pictures show under the cell that made them, and inside Markdown cells. You don't have to install or set up anything for that, but your terminal decides how good they look.

## Which terminals show real images

| Terminal | What you see |
|---|---|
| Ghostty 1.3 or newer, kitty | The real image, as sharp as your screen |
| Any other, such as WezTerm, iTerm2, Terminal or Konsole | The image drawn with colored blocks, two colors per character |
| Any terminal over mosh or in GNU screen | Colored blocks |

jupynvim finds out which one you have on its own. `:checkhealth jupynvim` says what it found and why.

## In tmux

tmux holds images back unless you allow them. Add this to your `tmux.conf`:

```tmux
set -g allow-passthrough on
```

To turn it on right away in a running tmux, run `tmux set -g allow-passthrough on`. Images then appear within about five seconds. Until then they show as colored blocks, and jupynvim tells you so once.

## Formats

PNG, JPEG, GIF, WebP, BMP and SVG. They can come from a cell's output, from a saved notebook, or from an image pasted into a Markdown cell. Animated GIFs, PNGs and WebPs play at their own speed. `:JupynvimPauseAnimations` pauses them all, and running it again lets them play.

A notebook with a hundred plots opens about as fast as one without, because each image is loaded only when you get near it.

## Size

An image shows at its natural size, and gets smaller when the window is too narrow for it. To limit it further, set the most screen lines or columns it may take:

```lua
require("jupynvim").setup({
  image_rows = 30,
  image_cols = 100,
})
```

If images are too small or too large on your display, set `image_scale`. At `2`, every point of the image covers two pixels of your screen in each direction. On a Mac the right value is found on its own.

## Save or delete an image

`<leader>nI` saves the current cell's image to a file, and `:JupynvimSaveImage <path>` saves it where you say. When a cell has several, you pick one. `<leader>nD` deletes an image from a Markdown cell.

## Text in SVG images

Text in an SVG uses the fonts on your computer. If none of them has the script it needs, such as Chinese or emoji, jupynvim downloads a font for it once. Set `fetch_fonts = false` if you don't want that. Such text then shows as boxes.

## How images are drawn

The `image_renderer` option chooses between three ways. You rarely need to change it.

| Value | What it does |
|---|---|
| `"placeholder"` | The default. The terminal ties the image to characters in the text, so it moves along when you scroll. Where that can't work, you get `"text"` |
| `"text"` | Colored blocks, in any terminal. An animation shows its first frame |
| `"kitty"` | Puts the image at a fixed place on the screen. It doesn't follow when you scroll |

`:JupynvimImageMode` changes it until you quit.

## Known problems

### Neovim 0.11

On Neovim 0.11, an image can be written to the terminal in the middle of a screen update. On rare occasions that leaves stray characters such as `66:97m` on the screen or breaks a cell's border. Run `:JupynvimPauseAnimations` if a GIF is playing, then `:mode`, which draws the screen again. Neovim 0.12 doesn't have this problem.

### Large or slow GIFs

A GIF that needs more memory than the terminal has for images is sent again and again while it plays. Over a slow connection it then skips frames or plays slower than it should. `:JupynvimPauseAnimations` stops it.

## More detail

[Image details](image-details.md) explains how jupynvim recognizes a terminal, how images travel to it, over SSH and through tmux too, and how memory is used.
