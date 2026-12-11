# Working in a notebook

This page goes one step further than the [quick start](../README.md#quick-start). The keys named here are the defaults, and the [keymaps table](../README.md#keymaps) lists all of them.

## The two modes

A notebook opens in **command mode**, as in JupyterLab and VS Code. Keys act on whole cells: `j` and `k` select one, `dd`, `yy` and `p` cut, copy and paste, and `a` and `b` add one above or below. `u` takes back the last cell you added, pasted, deleted or moved, and `<C-r>` redoes it.

`<CR>` or `i` opens the selected cell in **edit mode**, where you have plain Vim inside that one cell:

- `j`, `k`, `gg`, `G` and the paragraph and sentence motions stop at the cell's edges.
- `]c` and `[c` take you to the next or previous cell and keep you editing. A search, a jump to a diagnostic or a mouse click that lands in another cell does the same.
- An edit that would join two cells is taken back.
- `u` undoes your own edits. It never undoes an output that a run wrote.

`<Esc>` takes you back to command mode.

A notebook is one Neovim buffer, so splits, marks and search work as everywhere else. The borders and outputs are only drawn around your code, and the buffer holds just what you typed.

## Running cells

`<S-CR>` runs the cell and selects the next one. On the last cell it adds a new one and lets you type in it. `<C-CR>` runs the cell and stays there. `<leader>nR`, `<leader>nA` and `<leader>nB` run all cells, the ones above, or the ones below.

The number in a cell's border says in which order it ran. `[*]` means it is running, and a gray dot marks a cell that waits for its turn. When it's done, the bottom border shows how long it took. That time is saved in the notebook, and clearing the output removes it.

`<leader>ni` interrupts the code that is running, and `<leader>nx` restarts the kernel.

## Long outputs

A long output shows its first 500 lines and its last 5, with a marker between them.

- `<leader>no` shows every line, and pressing it again shortens the output.
- `<leader>nl` asks how many lines this cell should show.
- `<leader>nO` hides the whole output, plots included, or shows it again.

These keys only change what you see. The file keeps the full output, and the notebook doesn't count as modified. When you save and reopen the notebook, its outputs look the way you left them. To change the 500 for every notebook, set `max_output_lines`.

To move around in an output, press `<C-j>` while editing. The cursor goes from the code into the output, where you can search and copy as usual, and `<C-k>` goes back. In command mode, these two keys move between windows.

Colored output, such as Python tracebacks, looks the way it would in your terminal. See [Colors](colors.md#colors-in-outputs).

## Markdown cells

`<leader>nm` turns a cell into Markdown, and `<leader>ny` turns it back into code. You see the formatted text in command mode and the source in edit mode.

Images pasted into a Markdown cell by JupyterLab or VS Code show as images. In the source they appear as a short label, so that you don't scroll past pages of encoded image data. `<leader>nD` deletes one, and `u` brings it back.

`gx` opens the link under the cursor. In command mode you can also click a link.

## Saving

`:w` saves the notebook as a normal `.ipynb`, and anything in the file that jupynvim doesn't know is kept as it was. Running a cell counts as a change, so `:wqa` saves new outputs too.

Format on save works as in any other buffer, with a language server, conform.nvim, formatter.nvim, neoformat or ALE. Only code cells are formatted. [Language servers](language-servers.md#saving-and-formatting) has the details.

## Choosing a kernel

A kernel is the program that runs your code. A notebook remembers which one it uses, and that one starts when you open it. `<leader>nK` shows a list of the others, and `:JupynvimKernel` does the same.

For Python, jupynvim first looks for an environment that belongs to your project:

1. A folder named `.venv`, `venv` or `env`, next to the notebook or in a folder above it.
2. The default environment of a [Pixi](https://pixi.sh) project, `.pixi/envs/default`, when there is none of those.

It is used when `ipykernel` is installed in it, so you don't need to register a kernel for every project. To use only the kernels from `jupyter kernelspec list`, set `auto_venv = false`.

A notebook made with a version you don't have still opens. jupynvim then picks the closest kernel of the same language.

## Completion and hover

Completion and `K` ask the running kernel, so they know the variables you made in earlier cells. This works for Python, Julia, R and every other language whose kernel can answer.

If you use language servers, they work in notebooks too, and the two sets of answers are combined. While a cell runs, the kernel is busy and only the language server answers. [Language servers](language-servers.md) explains the setup.

## Widgets

Widgets are the sliders, progress bars and buttons that Python's ipywidgets makes. They need ipywidgets 8 next to `ipykernel`.

`tqdm.notebook` and `tqdm.auto` progress bars update while the code runs, and an Output widget collects what is printed or plotted inside it. A saved notebook shows its widgets again without a kernel.

For now, widgets are drawn as text and you can't click or drag them. An Image widget shows its format and size instead of the picture, and images inside an Output widget appear above its text.

## If something stops

When the program behind a notebook crashes, jupynvim starts it again and reconnects your open notebooks. Your edits and outputs stay, but the kernel starts over, so run the cells you need again. `:w` keeps working all the time. [Troubleshooting](troubleshooting.md#the-backend-stopped) says what to do if it doesn't come back.
