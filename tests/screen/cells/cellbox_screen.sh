#!/usr/bin/env bash
# The cell box (header, right border, spacing) on a real screen: a notebook in
# a real nvim under tmux, read back from the captured rows.
#
#   1  the first cell's top border is on screen when a notebook opens and when
#      its first cell, a markdown one, is entered: row 1 holds the border,
#      row 2 the first source line, and it stays so (the reveal must not be
#      undone a moment later); it comes back with every motion that brings the
#      view back to the top of the notebook (gg, k, a search, :1, [c, in
#      command mode and in the edit box, a long first cell's own gg and k),
#      with zz, z. and zt near the top and n mapped to nzzzv, with Enter on a
#      code first cell, after :copen and :cclose or a terminal made shorter and
#      taller again, when the notebook is shown again after another buffer,
#      and in each of two notebooks side by side with its own count; rows a
#      scroll key hid stay hidden through keys that move no view and resizes,
#      CTRL-X CTRL-E and CTRL-X CTRL-Y in insert and Replace mode among them;
#      a search typed in the command line (/, ?, :g/, :%s/ with 'inccommand',
#      <C-g> in it) previews its match near the top with the border on row 1,
#      Esc gives the old view back, Enter lands with the border, and a view the
#      preview leaves alone (a match in sight, a border a scroll key hid,
#      'noincsearch') is not touched; a short window and 'scrolloff' keep the
#      match on the screen, and the view is set once, not on every redraw
#   2  one blank row sits between a cell's last code line and its bottom
#      border, inside the frame with both side borders and, under the
#      selected cell, the far-left bar (which moves with j and k, with no
#      render); it keeps its edges at the window's first row, beside another
#      plugin's virtual rows and with a wide 'numberwidth', and it follows a
#      new last line typed in the edit box (insert mode and after Esc); its
#      interior has the window's own background, also in a window that is not
#      the current one when 'Normal' and 'NormalNC' differ
#   3  the right border is skipped only on a screen row where it would cover
#      text: a line that fills its row to the last column (exactly, to a dot,
#      a wide character that fits), the rows a long token or a wrap leaves
#      full, a line made as wide as the row by an inline hint added with no
#      render, the first rows a smooth scroll hides, also when it stops at a
#      double-width character that moved, and with nowrap; every other row
#      ends in the border, a blank last cell included, and no row ends in two
#   4  one blank row sits between the bottom border and the first output of a
#      text, an image and a widget cell (an IntSlider, an Output widget with
#      an image)
#   5  the motions inside a cell's edit box (gg, j, k, G) keep the cursor in the
#      edited cell on the rows they had before the box got its blank row:
#      line, screen row and mode after each key are a fixed list, conceal
#      stays 'conceallevel=2, concealcursor=nc' and no marker line shows
#   6  the right border takes the busy color on every row of a running cell
#      (middle rows and the blank row's two edges) and gives it back when the
#      cell is done
#   7  a first markdown cell that is a table wider than the window: the open
#      shows its rendered top rows, exactly the filler rows above line 1;
#      entering shows the edit box's top border and the first source line;
#      Esc, ]c, a click on another cell and a search jump out of the box bring
#      the table's rows back, the view following them, also on the way back to
#      the cell with k; a view on some of the rows goes to the box's border on
#      a jump into the cell; a view scrolled down the cell keeps its place;
#      shown again after another buffer, the notebook has all the rows back
#   8  tabs across a row end, at tabstops 8 and 4, 80 and 50 columns: read
#      against the same screen with the right border off, every blank last
#      cell has the border, every text cell keeps its character and nothing
#      else moves, also with a smooth scroll's first row inside a tab
#   9  a line of 100,000 characters costs the right border less than the
#      redraw budget on a real screen, at the top of the line and, past the one
#      walk of the line Neovim needs to get there, at its end; its rows on
#      screen have their border
#  10  a paragraph on one line, of more than the 512 bytes the walk reads at a
#      time, with curly quotes, accents and a dash: its rows in a markdown
#      cell's edit box and in a code cell's comment, read as in case 8
#  11  typing on a page of wrapped lines: a keystroke walks the line it changed
#      and no other, its work (instructions and the border's own garbage) stays
#      within its limit, and the right border stays inside the 1 ms a keystroke
#      has, at 80x60 and 200x55, in English and in Chinese
#  12  half page scrolls through wrapped text that was never on screen (the
#      cold path: the warm-up is off), on windows as wide as 380 columns: the
#      right border leaves the 4 ms budget room for Neovim's own redraw, and
#      the rows read as in case 8
#  13  a hint whose own blank lands in a row's last cell, and with nowrap a
#      double-width character across the window's edge: the border is there;
#      a blank that carries a mark in the last cell keeps the cell; a hint
#      over a row end with one character behind it: that row has the border
#  14  <C-f> through a notebook the warm-up has walked, in Thai, Hindi,
#      Arabic and tab separated Chinese at 380x100, tab separated Chinese at
#      240x70 and Thai in a markdown cell's edit box: the warm-up walked the page
#      before the first key, no line is walked by a key, the right border takes
#      under 1 ms of a key (median) and 4 ms (p95), and what the memo holds is
#      what the character at a time walk gives (and, in Arabic and Chinese, the
#      rows read as in case 8: tmux counts Thai and Hindi cells its own way)
#  15  a real vim.lsp.inlay_hint and an in-process server answering as basedpyright
#      does, the module loading after the plugin: the rows are right on the paint
#      that brings the hints, with no scroll or repaint, on a notebook just opened
#  16  typing on a page with marks on every second line: inlay hints on a page of
#      code and on a page of wrapped lines, and end-of-line text: the right border
#      stays inside the 1 ms a keystroke has, its work within its limit, and walks at
#      most the line it changed;
#      half page scrolls through wrapped text never seen, two hints on every line,
#      at 240x70 and 380x100: it stays inside the 4 ms a redraw has
#  17  a real vim.diagnostic with virtual text, spacing as a usual setup has it: a
#      line that ends a few cells from the row end has the border over the text's
#      blanks, a letter of the message keeps the last cell
#
#  18  ghost text over two row ends, as a completion plugin draws it: the middle row holds no
#      byte of the line, so its border is a float over the last cell. A blank there has the
#      border, a letter keeps the cell, also after a smooth scroll into the line; the float's
#      colors are an anchored border's of the same line, in command mode and in edit mode on
#      the cursor line, at 60 and 80 columns; they follow the groups they come from: a colorscheme
#      change, the same colorscheme loaded again, highlights set with no colorscheme, NormalNC in a
#      window that is not the current one, a 'winhighlight' that maps Normal, a highlight namespace
#      set on the window, a window with its own 'winhighlight' drawn before the notebook's, two
#      notebooks with a highlight changed, ghost text in a group a ColorScheme handler sets with default
#      = true and FloatBorder set after the colorscheme, 'cursorline'
#      with 'cursorlineopt' both (also in a window that is not the current one) and screenline (only
#      the cursor's own row, a float's row among them, also below a winbar); with a winbar the rows
#      are counted from the first text row and a run of floats to the window's last text row leaves
#      the statusline under it whole; with a namespace set on the window and its own 'winhighlight'
#      (either order) the float has the background drawn beside it
#  19  a tab-indented notebook ('tabstop' 8): rows made of a tab's cells only (7 tabs and a tag at
#      62 columns, 6 tabs at 50) and the row a hint of 10 cells runs onto at the end of a 70 cell
#      line (80 columns): each has the border, a float where no byte stands, read as in case 18,
#      with wrap and with a smooth scroll into the line; the same with a line Neovim counts one row
#      too many above another (the floats of the line below are placed by the rows drawn, at the
#      top and after one to three smooth scrolls), and after a view change and a redraw! that has the
#      statuscolumn evaluated again (the bare number width is drawn with no border over the tag's *);
#      'cursorlineopt' screenline with the cursor on a tab that runs over a row end: no CursorLine on
#      the float of the row it starts on, as Neovim paints none, and CursorLine with it on the first tab
#  20  'list' turned on by hand: only the blanks it draws as something else are text. Pages of
#      wrapped comments and code at 80 columns with the default 'listchars' and with space,
#      lead, multispace, leadmultispace and trail variants, wrap and nowrap, read as in case 8
#  21  the last cell beside other virtual text, in a real notebook: a real vim.diagnostic message
#      that reaches the edge with a blank there beside overlay indent guides (as snacks indent
#      draws them), a right_align text of another namespace, eol_right_align text, a tab in
#      end-of-line text, and ghost text at the end of a 70 cell line with 'breakat' a blank
#      alone: every row keeps its border or the other text's letter, no row ends in two borders
#  24  the life of the border's floats: none exists while no row needs one; ghost text over two row
#      ends brings one (or two), which stays for as long as it is shown (6 s in which nothing
#      redraws it, with no timer running, and after :fclose!, :only, a tab away and a suspended
#      nvim), moves with its row on a scroll, is hidden when the line leaves the view and closed
#      two to three seconds later, is hidden when the window shows another buffer (:enew, :bnext),
#      and is gone with its window (:only, and the notebook window closed); scrolling a page that
#      needs none sends no more bytes than with the floats off; every frame of a scroll past rows
#      with a float, a frame being the screen where nvim ends an update, shows no row of the
#      page that ends in the border where it ends in a letter (the reader's own test first; with
#      JNV_C24_FRAMES=N only that check runs, N times, as a diagnostic under load); 16
#      float rows in view cost the floats' code under 50 us a redraw
#
#  25  what a render leaves on the screen is what :redraw! draws (D16: a render writes only the marks that changed and
#      draws again only the cells whose draw-time state changed): after each of these changes and the renders it brings,
#      every row of the window, colors included, equals the screen after :redraw!. A character typed in a code cell, Enter
#      in the middle of a cell, o on a last line, dd of a last line, j and k across cells, Enter and Esc on a code cell and
#      on a markdown cell, a run's start and end with the busy ticker's ticks, a text output arriving and cleared, an image
#      output arriving, a cell added above and below, deleted, moved, undo and redo of a delete, a cell's type changed,
#      the window one column narrower, a second window, :colorscheme, typing in an edited markdown cell with a table,
#      outputs cut, expanded and hidden, widget bars over output rows, a notebook refreshed, a cell opened with a saved
#      output run again (printing nothing, printing late) and a cell run, a cell added and the first run again (the
#      frame's rows under its last line read too); after each step the marks and the rows equal those of the same
#      render after a clear
#
#  26  the topline's own gutter: a view whose first row is a cell separator (G in a notebook of 40 cells at
#      50 columns by 40 rows, the same separator with one to three rows of the filler above it, every
#      separator kind of a mixed notebook at every topfill with the cursor on the separator and below it,
#      and a wrapped line after another plugin's virtual lines taken through by <C-e> with 'smoothscroll' on
#      and off) has no stray piece of the previous cell's frame over the next cell's top border: each row of
#      the topline has the gutter CellMode._statuscol_for gives for the topline and the row, read from the
#      screen Neovim drew, and the capture has no row with a left border and neither text nor a right border
#  27  adding a cell keeps the first cell's top border on screen (issue #51): a notebook of one code cell at
#      the top of its window, a cell added below and above with b and a in command mode and with <leader>nb
#      and <leader>na: row 1 is the first cell's top border with its number, row 2 the line under it, the view
#      is at line 1 with every filler row above it, and it is so again 1.5 s later; a notebook whose first
#      cell is markdown keeps its rows above line 1 the same way through b. The cell's lines are written anew
#      by the add, which takes the border's marks and the view's topfill with them; the render puts the
#      border back and the view follows it (render.lua follow_fill)
#
#   bash tests/screen/cells/cellbox_screen.sh [case numbers...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

# True colors, as a real terminal gives, so a case can read a cell's color
# from a capture with escapes; screen_lib's init.lua otherwise as it is.
{ echo 'vim.o.termguicolors = true'; cat "$WORK/init.lua"; } > "$WORK/init.lua.new" \
  && mv "$WORK/init.lua.new" "$WORK/init.lua"
# (no terminal behind the pane answers the questions about pictures, and no answer within the timeout means text mode:
# the cases look at the rows of pictures, so the medium is taken by hand once the terminal is attached, as a terminal
# that took direct)
cat >> "$WORK/init.lua" <<'LUA'
do local I = require("jupynvim.notebook.image"); vim.api.nvim_create_autocmd("UIEnter", { once = true, callback = function() I.set_medium("direct") end }) end
LUA

# nbgen MODE FILE: the notebook MODE names, as nbformat 4.5 with a python3
# kernelspec. Every case of this file makes its notebook here.
#   hdr      code h1/h2, code h3, markdown "## end"
#   mdfirst  markdown "# Title", a blank line and "text", then code m1
#   sp       code s1/s2/s3, code t1, code u1/u2 (u2 a 200 character line
#            that wraps, the last line of the buffer)
#   gap      a stream output, a png, and the IntSlider and Output widget
#            cells (with the widget state) of the widgets fixture
#   d16      code to run for a text output, code that displays a png when run, a markdown cell with a
#            table, code with a saved output, code with a saved output that prints nothing, code with a
#            saved output that prints once the file d16go is next to the notebook, the IntSlider and Output
#            widget cells and code whose 40 line output is cut at 12 lines (case 25)
#   rb       one code cell of thirteen lines e1 to e13 that meet the window's
#            last column in different ways (case 3)
#   rbtab    one code cell of lines with tabs that cross a row end (case 8)
#   rblong   code a = 1, a list on one line of 100,000 characters, b = 2
#            (case 9)
#   rbpara   a markdown cell of one long paragraph, two more as comments in a
#            code cell, code z = 3 (case 10)
#   busy     one code cell of four lines that sleeps 6 s (case 6)
#   nav      six code cells of four lines (cN_lM = M), cell 2 with a stream
#            output of two lines (case 5)
#   mdtable  a markdown cell of a table of 8 columns headed "column number N
#            heading" with one data row, a blank line and "after the table",
#            then code m1 = 1 (case 7)
#   mdlong   the same table followed by 60 lines of text (mdl1 to mdl60), then
#            code m1 = 1 (case 7)
#   top      ten code cells of six lines (cN_lM = M) (case 1)
#   toplong  a code cell of 60 lines (c1_lM = M), then three of one line (case 1)
#   rbpage:KIND:COLS[:md]  one code cell of 500 comment lines of about two and
#            a half rows each at COLS columns, no two alike; KIND is ascii, cjk,
#            th (Thai), hi (Hindi), ar (Arabic) or tsvcjk (Chinese and numbers
#            separated by tabs), or code, lines of code as a Python file has them, a
#            median of 60 cells and one in six over 73; with md the cell is a markdown
#            cell and the lines have no comment mark (cases 11, 12, 14 and 16)
#   conceal:LANG:COLS[:N[:SEED]]  one code cell of N lines (60 by default) of LANG (py or lua) that
#            wrap at COLS columns, with `lambda`, `!=` and `None` (py) or `lambda` calls (lua) at random places
#            and, for each token, lines that put it at the end of a full row and over it (case 22); lua also
#            sets language_info.name
#   rbedge   one code cell of the lines case 13 reads
#   rbinlay  one code cell of definitions whose return type hint reaches the row's end (case 15)
#   rbdiag   one code cell of lines of every length near the row's end (case 17)
#   rbfloat  one code cell of lines of 42 and 62 cells, two of each (case 18), and filler lines
#   rbfloatcul  the two 62 cell lines of rbfloat, a line of 72 cells, '-' and a word that 'linebreak' moves on, fillers (case 18)
#   rbmix    one code cell of indented lines of 58 to 73 cells, a line of 70 cells and a filler (case 21)
#   rbfloatlong  the two 62 cell lines of rbfloat and sixty fillers; rbtabsmany  eight lines of 7 tabs and a tag, then fillers (case 24)
#   rbzpage  sixty lines, every sixth a line of 62 cells (g01 to g10, case 24), the rest r001 ... of 73 cells ending in Z
#   rbtabsdrift  two lines of 7 tabs and a tag above one of 6 (case 19: rows Neovim counts one too many above a float,
#                the second of them under one and above another)
#   rbtabs62, rbtabs50, rbtabs80   one code cell of a line of 7 tabs and a tag, of 6, of 70 cells (case 19), and two fillers
#   jump:N[:SEED], jumpmix:N[:SEED]   N code cells of four comment lines of words (100 to 170 cells, no two alike); with
#            jumpmix every cell after the first of a group of four is a markdown cell, a code cell with a text
#            output of three lines, or a code cell with an output of one line (case 26: G at 50x40 in jump:40
#            starts the view at a cell separator, the filler under the line above it hidden)
nbgen() {
  python3 - "$1" "$2" "$ROOT" <<'PY'
import base64, json, struct, sys, zlib
mode, path, root = sys.argv[1], sys.argv[2], sys.argv[3]
def code(i, src, outputs=()):
    return {"cell_type": "code", "id": f"c{i}", "metadata": {}, "source": src,
            "execution_count": 1 if outputs else None, "outputs": list(outputs)}
def md(i, src): return {"cell_type": "markdown", "id": f"c{i}", "metadata": {}, "source": src}
def png(w, h):
    rows = b"".join(b"\0" + b"".join(bytes((x * 7 % 256, y * 5 % 256, (x + y) % 256))
                                     for x in range(w)) for y in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
FIXTURE = root + "/tests/fixtures/widgets/widgets_gallery_saved.ipynb"
def gap_cells():
    wcells = [c for c in json.load(open(FIXTURE))["cells"] if c["id"] in ("w-intslider", "w-output")]
    assert [c["id"] for c in wcells] == ["w-intslider", "w-output"]
    return [code(1, "print('out')", [{"output_type": "stream", "name": "stdout", "text": "out\n"}]),
            code(2, "plot()", [{"output_type": "display_data", "metadata": {},
                                "data": {"image/png": base64.b64encode(png(160, 120)).decode(),
                                         "text/plain": "<Figure>"}}])] + wcells
def d16_cells():
    import os
    # case 25: a code cell to run for a text output, one that displays an image when run, a markdown cell with a
    # table, a code cell with a saved output, two more (one prints nothing, one prints late), the widget cells, and a
    # code cell with an output the cap cuts
    wcells = [c for c in json.load(open(FIXTURE))["cells"] if c["id"] in ("w-intslider", "w-output")]
    img = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg=="
    return [code(1, "print('t1')\nx = 1\ny = 2"),
            code(2, "import base64\nfrom IPython.display import Image, display\n"
                    "display(Image(data=base64.b64decode('" + img + "'), format='png'))"),
            md(3, "# Heading\n\ntext line\n\n| h1 | h2 |\n|----|----|\n| a | b |"),
            code(4, "f = 6\ng = 7", [{"output_type": "stream", "name": "stdout", "text": "saved\n"}]),
            code(6, "f2 = 1", [{"output_type": "stream", "name": "stdout", "text": "saved two\n"}]),
            code(7, "import os, time\ngo = %r\nwhile not os.path.exists(go): time.sleep(0.05)\nprint('late')"
                    % os.path.join(os.path.dirname(os.path.abspath(path)), "d16go"),
                 [{"output_type": "stream", "name": "stdout", "text": "early\n"}])] + wcells + [
            code(5, "h = 8", [{"output_type": "stream", "name": "stdout",
                               "text": "".join("long %d\n" % i for i in range(1, 41))}])]
CJK = ("\u8fd9\u4e2a\u51fd\u6570\u8ba1\u7b97\u8bad\u7ec3\u6570\u636e\u7684\u5e73\u5747\u635f\u5931"
       "\u5e76\u628a\u7ed3\u679c\u5199\u5165\u65e5\u5fd7\u6587\u4ef6\u7136\u540e\u6839\u636e\u9a8c"
       "\u8bc1\u96c6\u7684\u8868\u73b0\u8c03\u6574\u5b66\u4e60\u7387\u5982\u679c\u8fde\u7eed\u4e09"
       "\u4e2a\u5468\u671f\u6ca1\u6709\u6539\u5584\u5c31\u63d0\u524d\u505c\u6b62\u8bad\u7ec3\u6700"
       "\u540e\u4fdd\u5b58\u6700\u597d\u7684\u6a21\u578b\u53c2\u6570\u5230\u78c1\u76d8\u4e0a\u4f9b"
       "\u4ee5\u540e\u4f7f\u7528\u8fd9\u6837\u4e0b\u6b21\u53ef\u4ee5\u76f4\u63a5\u52a0\u8f7d\u800c"
       "\u4e0d\u7528\u91cd\u65b0\u8bad\u7ec3\u6574\u4e2a\u6a21\u578b\u8282\u7701\u5927\u91cf\u7684"
       "\u65f6\u95f4\u548c\u8ba1\u7b97\u8d44\u6e90")
# one paragraph on one line, the way a markdown cell is usually written
SENT = {
    "A": "Na\u00efve baselines aren\u2019t enough here: the r\u00e9sum\u00e9 classifier needs a richer feature set.",
    "B": "We don\u2019t train the model on the held-out split \u2014 that\u2019s what the \u201cvalidation\u201d set is for.",
    "C": "The caf\u00e9 dataset (see M\u00fcller et al.) has 1,200 rows; each row\u2019s label is one of five classes.",
    "D": "It\u2019s worth noting that the learning rate \u2192 0 as training ends, so the loss curve flattens.",
    "E": "Results are in the table below, where each column is one run of the experiment with its own seed.",
}
def para(order): return " ".join(SENT[c] for c in order)
NB = {
    "hdr": lambda: [code(1, "h1 = 1\nh2 = 2"), code(2, "h3 = 3"), md(3, "## end")],
    "mdfirst": lambda: [md(1, "# Title\n\ntext"), code(2, "m1 = 1")],
    "one": lambda: [code(1, "o1 = 1")],
    "sp": lambda: [code(1, "s1 = 1\ns2 = 2\ns3 = 3"), code(2, "t1 = 1"),
                   code(3, "u1 = 1\nu2 = '" + "x" * 200 + "zz'")],
    "gap": gap_cells,
    "d16": d16_cells,
    "rb": lambda: [code(1, "\n".join([
        "e1 = '" + "a" * 66 + "'",                      # 73 cells, exactly the text width
        "e2 = '" + "b" * 65 + "'",                      # 72, one free column
        "e3 = '" + "c" * 200 + "'",                     # a 202 cell word: its own rows
        "e4 = " + "word " * 30,                         # padded rows
        "e5 = obj." + "d" * 63 + ".method(1)",          # a dot in the last column
        # 'linebreak' moves a word that does not fit the rest of a row to the
        # next row, so e6 and e7 have no space: the wide characters then meet
        # the row end as they would in a long identifier or a URL
        "e6='" + "f" * 67 + "\u4e16'",                   # a wide character that fits (columns 72, 73)
        "e7='" + "g" * 68 + "\u4e16\u754c'",             # a wide character that does not fit
        "\te8 = '" + "h" * 58 + "'",                    # a tab (8 cells, tabstop is set to 8) and 65 more: 73
        "e9 = 1",
        "e10 = 2",
        "e11='" + "k" * 150 + "'",                      # a token from the row start, three rows
        "e12='" + "m" * 67 + " ",                       # 73 cells, the last one a trailing space
        # a string of Chinese: the word does not fit after "e13 = ", so the
        # string starts row 2, where its 36th character does not fit (a filler
        # ends the row and it moves to row 3), and rows 3 and 4 are full
        'e13 = "' + CJK + '"']))],
    "rbtab": lambda: [code(1, "\n".join([
        "a" * 72 + "\t" + "b" * 66 + " tail",           # a tab over the row end, a word that does not fit
        "\t\t\tif x: value, else\tlearning_rate plt\tlearning_rate, value, numpy",
        "\tdef f(a, b):\t# a comment aligned with a tab that runs on past the end of the row and wraps",
        "h = '" + "\t".join("%032x" % (i * 2654435761 % 2 ** 128) for i in range(1, 9)) + "'",
        "c" * 80 + "\t" + "d" * 60 + " e",              # the same on a continuation row
        "y" * 72 + "\t",                                # a tab at the end of the line
        "\t\t\t" + "o" * 60 + "\t" + "n" * 68 + " " + "x" * 18,  # tabstop 4: as the first line, after indent
        "a" * 41 + "\t" + "b" * 42,                     # tabstop 4, 50 columns: the same
        "tend = 1"]))],
    "rblong": lambda: [code(1, "a = 1\ndata = [" + "1234, " * 16666 + "]\nb = 2")],
    "rbpara": lambda: [md(1, para("ABCDBCDBCDBBEEAAAA")),
                       code(2, "# " + para("DCAABDDEDAB") + "\n# " + para("AACECBDACBBEA")),
                       code(3, "z = 3")],
    "busy": lambda: [code(1, "import time\nb1 = 1\nb2 = 2\ntime.sleep(6)")],
    "nav": lambda: [code(i, "\n".join("c%d_l%d = %d" % (i, j, j) for j in range(1, 5)),
                         [{"output_type": "stream", "name": "stdout", "text": "out2_1\nout2_2\n"}] if i == 2 else ())
                    for i in range(1, 7)],
    "mdtable": lambda: [md(1, "\n".join([
        "| " + " | ".join("column number %d heading" % n for n in range(8)) + " |",
        "|" + "---|" * 8,
        "| " + " | ".join("value %d" % n for n in range(8)) + " |",
        "",
        "after the table"])), code(2, "m1 = 1")],
    "mdlong": lambda: [md(1, "\n".join([
        "| " + " | ".join("column number %d heading" % n for n in range(8)) + " |",
        "|" + "---|" * 8,
        "| " + " | ".join("value %d" % n for n in range(8)) + " |",
        ""] + ["mdl%d" % n for n in range(1, 61)])), code(2, "m1 = 1")],
    "top": lambda: [code(i, "\n".join("c%d_l%d = %d" % (i, j, j) for j in range(1, 7))) for i in range(1, 11)],
    "toplong": lambda: [code(1, "\n".join("c1_l%d = %d" % (j, j) for j in range(1, 61)))]
                       + [code(i, "c%d = 1" % i) for i in range(2, 5)],
    "rbedge": lambda: [code(1, "\n".join([
        "h = " + "a" * 68 + "(1)",                      # a type hint's blank lands in the last cell
        "n = " + "b" * 68 + "世" + "c" * 10,            # nowrap: a wide character across the edge
        "世" * 60,                                      # nowrap: every other cell starts one
        "x" * 72 + " \u0301 tail of the line runs on",   # a blank that carries a mark in the last cell
        "y" * 72 + " tail of the line runs on",         # a plain blank there
        "w = " + "d" * 67 + "x-" + "e" * 80,            # a hint over the row end: the - alone behind it
        "v = " + "f" * 66,                              # ghost text at its end runs onto a row of its own
        "z = 1"]))],
    "rbinlay": lambda: [code(1, "\n".join([
        "import pandas as pd",
        "def summarize_the_training_run_for_this_experiment(history, seed=0):",   # with ' -> None', 76 cells: wraps
        "    return history",
        "def summarize_the_training_run_for_experiment(history, seed=0):",        # 71: fits
        "    return history",
        "def summarize_the_training_run_for_the_experiment(history, s=0):",       # 72: one free cell
        "    return history",
        "def summarize_the_training_run_for_the_experiments(history, s=0):",      # 73: the ':' in the last cell
        "    return history",
        "total = summarize_the_training_run_for_this_experiment(frame, 123)",     # ': DataFrame' at the name: wraps
        "print(total)"])), code(2, "print('next cell')")],
    "rbfloat": lambda: [code(1, "\n".join([
        "ga80 = '" + "a" * 53 + "'", "gb80 = '" + "b" * 53 + "'",      # 62 cells: ghost text of 85 runs over two row ends at 80 columns
        "ga60 = '" + "a" * 33 + "'", "gb60 = '" + "b" * 33 + "'",      # 42 cells: the same at 60 columns
        "zz1 = 1", "zz2 = 2", "zz3 = 3"]))],
    "rbfloatcul": lambda: [code(1, "\n".join([
        "ga80 = '" + "a" * 53 + "'", "gb80 = '" + "b" * 53 + "'",
        "hb80='" + "a" * 65 + "x-" + "y" * 67 + "zzzzz'",               # a hint at its '-' (byte 72): R33's row behind it
        "zz1 = 1", "zz2 = 2", "zz3 = 3"]))],
    "rbmix": lambda: [code(1, "\n".join(
        ["        d%02d = '" % n + "b" * (n - 8 - 8 - 4 + 1) + "'" for n in range(58, 74)] + ["t70 = '" + "a" * 62 + "'", "z = 1"]))],
    "rbfloatlong": lambda: [code(1, "\n".join([
        "ga80 = '" + "a" * 53 + "'", "gb80 = '" + "b" * 53 + "'"] + ["zz%d = %d" % (n, n) for n in range(1, 61)]))],
    "rbzpage": lambda: [code(1, "\n".join(
        (["g%02d = '" % (n // 6) + "a" * 53 + "'"] if n % 6 == 0 else ["r%03d = " % n + "x" * 65 + "Z"]) [0] for n in range(1, 61)))],
    "rbtabsmany": lambda: [code(1, "\n".join(["\t" * 7 + "*tag*"] * 8 + ["zz%d = %d" % (n, n) for n in range(1, 41)]))],
    "rbtabsdrift": lambda: [code(1, "\n".join(["\t" * 7 + "*tag*", "\t" * 7 + "*tag*", "\t" * 6 + "*tag*", "zz1 = 1", "zz2 = 2"]))],
    "rbtabs62": lambda: [code(1, "\n".join(["\t" * 7 + "*tag*", "zz1 = 1", "zz2 = 2"]))],
    "rbtabs50": lambda: [code(1, "\n".join(["\t" * 6 + "*tag*", "zz1 = 1", "zz2 = 2"]))],
    "rbtabs80": lambda: [code(1, "\n".join(["t70 = '" + "a" * 62 + "'", "zz1 = 1", "zz2 = 2"]))],
    "rbdiag": lambda: [code(1, "\n".join(
        ["import foo"] + ["d%02d = '" % n + "b" * (n - 8) + "'" for n in range(58, 74)] + ["z = 1"]))],
}
# the other scripts of case 14: a pool of words each
POOLS = dict(
    th="การฝึกอบรมโมเดลใช้เวลา ดังนั้นเราจึงบันทึก ค่าความสูญเสีย ทุกรอบ และเก็บน้ำหนักที่ดีที่สุด".split(),
    hi="प्रशिक्षण में समय लगता है इसलिए हम हर चरण में नुकसान लिखते हैं और सबसे अच्छे भार रखते हैं".split(),
    ar="التدريب يستغرق بعض الوقت لذلك نسجل الخسارة في كل مرحلة ونحتفظ بأفضل الأوزان".split(),
    tsvcjk=["2021-11-02", "中文列", "0.0001", "数据集", "1.2345", "训练"],
)
def rbcode():
    seed, out = 11, []
    names = "frame columns window history result values config params metric batch index".split()
    for i in range(500):
        seed = (seed * 75 + 74) % 65537
        n = (34, 44, 52, 58, 60, 62, 66, 70, 76, 86, 40, 56)[seed % 12]
        t = " " * (seed % 3 * 4) + "%s_%d = compute(" % (names[seed % 11], i)
        k = seed
        while len(t) < n:
            k = (k * 75 + 74) % 65537
            t += names[k % 11] + ", "
        out.append(t.rstrip(", ") + ")")
    assert len(set(out)) == len(out), "two lines alike"
    return [code(1, "\n".join(out))]
def rbpage(kind, cols, is_md=False):
    if kind == "code":
        return rbcode()
    W, seed = cols - 7, 7
    words = "training the model on data takes a while so we log validation loss per epoch and keep the best weights".split()
    cjk = "这个函数计算训练数据的平均损失，并把结果写入日志文件。然后根据验证集的表现调整学习率；如果连续三个周期没有改善就提前停止训练。"
    out = []
    for i in range(500):
        p, n = [], 0
        if kind in POOLS:
            pool = POOLS[kind]
            while n < W * 3:
                seed = (seed * 75 + 74) % 65537
                w = pool[seed % len(pool)]
                n += len(w) + 1
                p.append(w)
            text = ("\t" if kind == "tsvcjk" else " ").join(p)
        else:
            while n < W * 2.5:
                seed = (seed * 75 + 74) % 65537
                if kind == "ascii":
                    w = words[seed % len(words)]
                    n += len(w) + 1
                else:
                    a = seed % (len(cjk) - 8)
                    w = cjk[a:a + 8]
                    n += 16
                p.append(w)
            text = (" " if kind == "ascii" else "").join(p)
        out.append(text if is_md else "# " + text)
    assert len(set(out)) == len(out), "two lines alike"
    return [md(1, "\n".join(out)) if is_md else code(1, "\n".join(out))]
if mode.startswith("rbpage:"):
    _, kind, cols, *rest = mode.split(":")
    NB[mode] = lambda: rbpage(kind, int(cols), rest == ["md"])
JWORDS = "frame epoch a of result data batch output gradient model layer train loss weight bias accuracy value test input the".split()
def jline(seed):
    # a comment line of words, 100 to 170 cells
    seed = (seed * 75 + 74) % 65537
    want, t = 100 + seed % 71, "#"
    while len(t) < want:
        seed = (seed * 75 + 74) % 65537
        t += " " + JWORDS[seed % len(JWORDS)]
    return t, seed
def jtext(n, seed):
    out = []
    for _ in range(n):
        t, seed = jline(seed)
        out.append(t)
    return "\n".join(out), seed
def jump(n, mixed=False, seed=1):
    # case 26: n code cells of four long comment lines each, so a view that starts at a cell separator
    # is reached by G (50 columns by 40 rows); mixed: every cell after the first of a group of four is a
    # code cell with a text output, a markdown cell, or a code cell with a stream output of three lines
    cells = []
    for i in range(1, n + 1):
        src, seed = jtext(4, seed)
        kind = (i - 1) % 4 if mixed else 0
        if kind == 1:
            cells.append(md(i, src.replace("# ", "")))
        elif kind in (2, 3):
            cells.append(code(i, src, [{"output_type": "stream", "name": "stdout",
                                       "text": "".join("out %d.%d\n" % (i, j) for j in range(1, 4 if kind == 2 else 2))}]))
        else:
            cells.append(code(i, src))
    return cells
if mode.startswith("jump:"):
    _, n, *rest = mode.split(":")
    NB[mode] = lambda: jump(int(n), False, int(rest[0]) if rest else 1)
if mode.startswith("jumpmix:"):
    _, n, *rest = mode.split(":")
    NB[mode] = lambda: jump(int(n), True, int(rest[0]) if rest else 1)
def conceal_cell(lang, cols, n=60, seed=3):
    W, out = cols - 7, []
    if lang == "py":
        toks = ["lambda", "!=", "None", "alpha", "beta_value", "x", "frame", "(", ")", ",", "->", "n"]
    else:
        toks = ["lambda", "alpha", "beta", "x", "frame", "lambda", "y"]
    for i in range(n):
        seed = (seed * 75 + 74) % 65537
        target = W // 2 + seed % (2 * W)
        p, size = [], 0
        while size < target:
            seed = (seed * 75 + 74) % 65537
            t = toks[seed % len(toks)]
            p.append(t)
            size += len(t) + 2
        out.append(("v%d = " % i + " ".join(p)) if lang == "py" else ("v%d(" % i + ", ".join(p) + ")"))
    # each token at the end of a full row, over the row end and just past it
    for tok in (("lambda", "!=", "None") if lang == "py" else ("lambda",)):
        for off in range(-len(tok), len(tok) + 1):
            if lang == "py":
                out.append("q" * max(W - len(tok) + off, 1) + tok + " zz")
            else:
                out.append("local " + "q" * max(W - 9 - len(tok) + off, 1) + " = " + tok)
    return [code(1, "\n".join(out))]
if mode.startswith("conceal:"):
    _, lang, cols, *rest = mode.split(":")
    NB[mode] = lambda: conceal_cell(lang, int(cols), *[int(x) for x in rest])
meta = {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}
if mode.startswith("conceal:lua"):
    meta["language_info"] = {"name": "lua"}
if mode in ("gap", "d16"):   # the widget views are read from the notebook's saved widget state
    meta["widgets"] = json.load(open(FIXTURE))["metadata"]["widgets"]
json.dump({"cells": NB[mode](), "nbformat": 4, "nbformat_minor": 5, "metadata": meta}, open(path, "w"))
PY
}

cap() { tmux capture-pane -p -t "=$S:"; }
# with the color and style escapes
cape() { tmux capture-pane -p -e -t "=$S:"; }
# and with the blanks at a row's end, whose background it shows
capen() { tmux capture-pane -p -e -N -t "=$S:"; }
# settle_cap FILE [cap|cape]: the screen in FILE once two captures 0.3 s apart
# are the same (a redraw after a command can land a moment after it), 6 s at
# most. A capture read for an exact row or a count of rows after a command or
# a key is taken this way: nv_sync proves nvim ran what came before it, not
# that it has drawn it, nor that tmux has the rows it drew.
settle_cap() {
  local cmd="${2:-cap}" a b n=0
  rm -f "$1.win"
  a="$($cmd)"
  while [ "$n" -lt 20 ]; do
    sleep 0.3
    b="$($cmd)"
    [ "$a" = "$b" ] && break
    a="$b"; n=$((n + 1))
  done
  printf '%s\n' "$a" > "$1"
}
# win_rows: the current window's rows on the screen ("TOP HEIGHT", TOP from 1)
# in $WORK/winrows, for the captures settle_win takes until the layout changes
win_rows() {
  lua_cmd '__rec("winrows " .. vim.fn.win_screenpos(0)[1] .. " " .. vim.api.nvim_win_get_height(0))'
  grep '^winrows ' "$WORK/rec" | tail -1 | cut -d' ' -f2- > "$WORK/winrows"
}
# settle_win FILE [cap|cape]: settle_cap, and the rows win_rows recorded in
# FILE.win, which check_py hands a check of FILE as win, the window's rows of
# the capture. A count of rows reads those, never the command line row under
# them, which echoes the last command typed (a long one over several rows) and
# any message.
settle_win() {
  settle_cap "$@"
  cp "$WORK/winrows" "$1.win"
}

# nv_grid_has MARK: nvim's own screen (the cells it last drew, read over its
# server socket by screen_lib's grid.lua, as screen_evidence reads them) has a
# row with MARK. Nothing is sent to nvim and nothing in it changes.
nv_grid_has() {
  [ -s "$WORK/addr" ] || return 1
  rm -f "$WORK/grid.open"
  { perl -e 'alarm 10; exec @ARGV' nvim --clean -l "$WORK/grid.lua" "$(cat "$WORK/addr")" "$WORK/grid.open" \
      </dev/null >/dev/null 2>&1; } 2>/dev/null || return 1
  grep -qF -- "$1" "$WORK/grid.open"
}

# open_nb FILE COLS ROWS MARK [grid]: nvim on FILE (under $WORK) in a fresh COLSxROWS
# window of this script's tmux server, once MARK shows on the screen (20 s at
# most, then a FAIL) and nvim has taken a command. The state dir is the same
# for every open of a case; a case that wants a fresh one removes it.
# With grid, MARK is looked for on nvim's own screen (nv_grid_has), for a page
# tmux cannot keep: tmux counts the cells of a Thai or Hindi vowel sign its
# own way (SARA AM, a conjunct: cases 14 and 23 read no row of those pages off
# its screen), so a full row of that text runs past tmux's row end, and on the
# last row that scrolls tmux's copy up by one. The first paint of an open draws
# the first cell's top border (its "#1 ") on the top row, and that scroll takes
# it off tmux's copy, where nvim, which drew it, never draws it again.
open_nb() {
  stop_session
  rm -f "$WORK/addr"
  tmux new-session -d -s "$S" -x "$2" -y "$3"
  tmux set-option -t "=$S:" status off
  tmux send-keys -t "=$S:" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua $1" Enter
  local n=0 end=$((SECONDS + 21))
  if [ "${5:-}" = grid ]; then
    until nv_grid_has "$4"; do
      if [ "$SECONDS" -ge "$end" ]; then fail_later "open $1: '$4' never showed on nvim's own screen within 20 s"; return 1; fi
      sleep 0.2
    done
  else
    until cap | grep -qF -- "$4"; do
      n=$((n + 1))
      if [ "$n" -gt 100 ]; then fail_later "open $1: '$4' never showed within 20 s"; return 1; fi
      sleep 0.2
    done
  fi
  nv_sync
}

# quit_nb: leave without saving and wait until that nvim has ended
quit_nb() {
  k Escape; k Escape; k ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15 s of :qa!"
}

# lua_cmd CODE: run Lua in the open nvim as a command, typed literally, and
# wait until it has run (normal mode only)
lua_cmd() {
  tmux send-keys -t "=$S:" -l ":lua $1"
  tmux send-keys -t "=$S:" Enter
  nv_sync
}

# render_quiet: wait until no render has run for 1.2 s (a notebook just
# opened still has late ones: the kernel's first status), 10 tries at most.
# Each reading is a line "rn N" in $WORK/rec.
render_quiet() {
  local a b n=0
  while [ "$n" -lt 10 ]; do
    lua_cmd '__rec("rn " .. require("jupynvim.notebook.render")._render_n)'
    a="$(grep '^rn ' "$WORK/rec" | tail -1)"
    sleep 1.2
    lua_cmd '__rec("rn " .. require("jupynvim.notebook.render")._render_n)'
    b="$(grep '^rn ' "$WORK/rec" | tail -1)"
    [ "$a" = "$b" ] && return 0
    n=$((n + 1))
  done
  fail_later "renders never went quiet after the open"
  return 1
}

# wait_screen PYEXPR SECS: poll the screen every 0.2 s until the Python
# expression holds (lines is the list of the rows, text the whole capture),
# for at most SECS. The last capture stays in $WORK/last.txt; 1 on timeout.
wait_screen() {
  local end=$((SECONDS + $2))
  while :; do
    cap > "$WORK/last.txt"
    python3 - "$WORK/last.txt" "$1" <<'PY' && return 0
import sys
text = open(sys.argv[1], encoding="utf-8").read()
lines = text.split("\n")
sys.exit(0 if eval(sys.argv[2], {"lines": lines, "text": text}) else 1)
PY
    [ "$SECONDS" -ge "$end" ] && return 1
    sleep 0.2
  done
}

# check_cap NAME FILE PYEXPR: ok or FAIL (through fail_later) by a Python
# expression over a saved capture (lines, text); a FAIL shows the first rows
check_cap() {
  local out
  if out="$(python3 - "$2" "$3" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
lines = text.split("\n")
if eval(sys.argv[2], {"lines": lines, "text": text}):
    sys.exit(0)
for i, l in enumerate(lines[:6]):
    print(f"     row {i + 1}: {l!r}")
sys.exit(1)
PY
)"; then
    echo "ok $1"
  else
    fail_later "$1"
    printf '%s\n' "$out" >&2
  fi
}

# check_py NAME FILE: ok or FAIL (through fail_later) by Python source on
# stdin, run over a saved capture (lines, text, PH the image placeholder
# character, win the window's rows when settle_win took it, else None); the
# source sets ok, and detail for the FAIL message
check_py() {
  local name="$1" file="$2" src out
  src="$(cat)"
  if out="$(python3 -I - "$file" "$src" <<'PY'
import os, sys
text = open(sys.argv[1], encoding="utf-8").read()
env = {"lines": text.split("\n"), "text": text, "PH": "\U0010EEEE", "ok": False, "detail": "", "win": None}
if os.path.exists(sys.argv[1] + ".win"):
    top, height = map(int, open(sys.argv[1] + ".win").read().split())
    env["win"] = env["lines"][top - 1:top - 1 + height]
exec(sys.argv[2], env)
if env["ok"]:
    sys.exit(0)
print(env["detail"])
sys.exit(1)
PY
)"; then
    echo "ok $name"
  else
    fail_later "$name"
    printf '%s\n' "$out" >&2
  fi
}

# top_view NAME PYEXPR MODE SEL [WANT]: after a key, rows 1 and 2 hold what
# PYEXPR says (3 s at most: a render can be queued behind the key), the cell
# mode and the selected cell are MODE and SEL, and the view starts at line 1 with
# all the rows above it, or, with WANT, with WANT of them. A reading is "top
# FILLER_ROWS_ABOVE_LINE_1 TOPFILL TOPLINE MODE SELECTED_CELL".
TOP_REC='local v = vim.fn.winsaveview() local b = vim.api.nvim_get_current_buf() local C = require("jupynvim.notebook.cellmode") __rec("top " .. require("jupynvim.notebook.render").fill_above(b, 1) .. " " .. v.topfill .. " " .. v.topline .. " " .. C.mode(b) .. " " .. C.selected_idx(b))'
top_view() {
  nv_sync
  wait_screen "$2" 3
  cap > "$WORK/top_view.txt"
  rm -f "$WORK/rec"
  lua_cmd "$TOP_REC"
  check_cap "$1: row 1 and row 2" "$WORK/top_view.txt" "$2"
  check_py "$1: $3 mode, cell $4 selected, the view at line 1 with ${5:-all the} rows above it" "$WORK/top_view.txt" <<PY
rec = [l.split() for l in open("$WORK/rec").read().split("\n") if l.startswith("top ")]
r = rec[0] if rec else ["top", "0", "x", "0", "", ""]
want = "${5:-}" or r[1]
ok = len(rec) == 1 and r[2] == want and int(r[1]) > 0 and r[3] == "1" and r[4:] == ["$3", "$4"]
detail = "fill_above, topfill, topline, mode, selected: %r" % rec
PY
}

# ins_view NAME PYEXPR TOPFILL TOPLINE MODE LINE: the same from insert or
# Replace mode, which a typed command would leave: rows 1 and 2 hold what
# PYEXPR says (3 s at most), and <F9>, an insert-mode map to a Lua function
# that keeps the mode (INS_MAP), reads the view as TOPFILL filler rows above
# line TOPLINE, the mode MODE and the cursor on line LINE. A reading is
# "ins TOPFILL TOPLINE MODE LINE".
INS_MAP='vim.keymap.set("i", "<F9>", function() local v = vim.fn.winsaveview() __rec("ins " .. v.topfill .. " " .. v.topline .. " " .. vim.api.nvim_get_mode().mode .. " " .. v.lnum) end)'
ins_view() {
  wait_screen "$2" 3
  cap > "$WORK/ins_view.txt"
  rm -f "$WORK/rec"
  tmux send-keys -t "=$S:" F9
  local n=0
  until grep -q '^ins ' "$WORK/rec" 2>/dev/null; do
    n=$((n + 1))
    [ "$n" -gt 30 ] && break
    sleep 0.1
  done
  check_cap "$1: row 1 and row 2" "$WORK/ins_view.txt" "$2"
  check_py "$1: mode $5, line $6, the view at line $4 with $3 rows above it" "$WORK/ins_view.txt" <<PY
try:
    rec = [l.split() for l in open("$WORK/rec").read().split("\n") if l.startswith("ins ")]
except OSError:
    rec = []
ok = rec == [["ins", "$3", "$4", "$5", "$6"]]
detail = "topfill, topline, mode, line: %r" % rec
PY
}

# The first cell's top border is a virtual line above buffer line 1, so a
# window starts on line 1 with the filler rows above it scrolled off unless
# the view asks for them. Each open below must show that border on row 1 and
# keep showing it. A motion that moves the cursor up to the top of the notebook
# leaves the view on line 1 with those rows scrolled off too (Neovim scrolls
# them in for a scroll key only), and so do zz, z. and zt there, so every such
# key must bring them back; a scroll key is the user's own view.
# c1_resize: the terminal made 8 rows, then 20 again, with no key between,
# each once nvim drew that size (its status line is on the window's last row)
c1_resize() {
  tmux resize-window -t "=$S:" -x 100 -y 8
  wait_screen "len(lines) <= 9 and 'top.ipynb' in lines[6]" 3 || fail_later "the terminal never showed nvim at 8 rows"
  tmux resize-window -t "=$S:" -x 100 -y 20
  wait_screen "len(lines) >= 20 and 'top.ipynb' in lines[18]" 3 || fail_later "the terminal never showed nvim at 20 rows again"
}
# c1_preview: a search typed in the command line previews its match (the 'incsearch' and 'inccommand' of Neovim's
# defaults) with the view Neovim gives it: near the top of the notebook that is line 1 at topfill 0, which hides the
# first cell's top border. The preview keeps the border on row 1 (D15); Esc gives the old view back, Enter lands
# with the border, and a view the preview leaves alone (a match in sight, a border a scroll key hid, no incsearch)
# stays as it was. The screen is read while the command line is open, with no Enter.
c1_pv_reveals() {
  lua_cmd '__rec("pv " .. tostring(require("jupynvim.notebook.cellmode")._preview_reveals))'
  grep '^pv ' "$WORK/rec" | tail -1 | cut -d' ' -f2
}
# c1_pv_same NAME BEFORE AFTER: the window's rows (not the status line, whose ruler follows the preview's cursor, and
# not the command line) are the same in the two captures
c1_pv_same() {
  check_py "$1" "$3" <<PY
a = open("$2", encoding="utf-8").read().split("\n")[:18]
ok = a == lines[:18]
detail = "rows differ:\n" + "\n".join("     %d: %r | %r" % (i + 1, x, y) for i, (x, y) in enumerate(zip(a, lines[:18])) if x != y)
PY
}
c1_preview() {
  local TOP="'╭' in lines[0] and 'c1_l1 = 1' in lines[1]" BARE="'c1_l1 = 1' in lines[0]"
  local TOPB="$TOP"
  local r0 r1 h0 h1
  open_nb top.ipynb 100 20 'c1_l1 = 1'
  render_quiet
  lua_cmd 'vim.o.inccommand = "nosplit"'
  rm -f "$WORK/rec"
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3 || fail_later "the search preview: G did not leave the top of the notebook"
  settle_cap "$WORK/c1_pv_base.txt"
  r0="$(c1_pv_reveals)"
  type_text '/c1_l3'
  wait_screen "$TOPB" 3
  cap > "$WORK/c1_pv_a.txt"
  check_cap "search preview, /c1_l3 from G: row 1 is the top border, row 2 the first line, the command line the pattern" \
    "$WORK/c1_pv_a.txt" "$TOPB and '/c1_l3' in lines[19]"
  k C-g
  wait_screen "$TOPB" 3
  cap > "$WORK/c1_pv_ctrlg.txt"
  check_cap "search preview, <C-g> to the next match (the only one): the screen follows Neovim, the border on row 1" \
    "$WORK/c1_pv_ctrlg.txt" "$TOPB and '/c1_l3' in lines[19]"
  k Escape
  nv_sync
  settle_cap "$WORK/c1_pv_esc.txt"
  c1_pv_same "search preview, Esc gives back the screen of before the /" "$WORK/c1_pv_base.txt" "$WORK/c1_pv_esc.txt"
  type_text '/c1_l3'
  k Enter
  top_view "search preview, Enter on /c1_l3 lands with the border on row 1" "$TOP" command 1
  rm -f "$WORK/rec"
  lua_cmd '__rec("ln " .. vim.fn.line("."))'
  check_cap "search preview, Enter: the cursor is on c1_l3" "$WORK/rec" "'ln 3' in lines"
  # the command line is over: a scroll key at the top hides the border and the provider no more brings it back
  k C-e
  top_view "search preview, <C-e> after the search landed: the border goes and stays off" "$BARE" command 1 0
  k gg
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  type_text '?c1_l1'
  wait_screen "$TOPB" 3
  cap > "$WORK/c1_pv_b.txt"
  check_cap "search preview, ?c1_l1 from G: the border on row 1, the command line the pattern" \
    "$WORK/c1_pv_b.txt" "$TOPB and '?c1_l1' in lines[19]"
  k Escape
  nv_sync
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  type_text ':g/c1_l2'
  wait_screen "$TOPB" 3
  cap > "$WORK/c1_pv_c.txt"
  check_cap "search preview, :g/c1_l2 from G: the border on row 1, the command line the pattern" \
    "$WORK/c1_pv_c.txt" "$TOPB and ':g/c1_l2' in lines[19]"
  k Escape
  nv_sync
  # :%s with 'inccommand' nosplit: the view goes to line 1 or stays; whenever line 1 is on the screen its border is
  # the row above it, and Esc leaves the buffer as it was
  lua_cmd '__rec("buf " .. vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")))'
  h0="$(grep '^buf ' "$WORK/rec" | tail -1)"
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  type_text ':%s/c1_l1/X'
  sleep 1
  cap > "$WORK/c1_pv_s.txt"
  check_cap "search preview, :%s/c1_l1/X from G: whenever line 1 is on the screen its border is row 1" \
    "$WORK/c1_pv_s.txt" "'╭' in lines[0] or not ('c1_l1 = 1' in text or 'X = 1' in text)"
  k Escape
  nv_sync
  lua_cmd '__rec("buf " .. vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")))'
  h1="$(grep '^buf ' "$WORK/rec" | tail -1)"
  holds "search preview, Esc after :%s/c1_l1/X leaves the buffer unchanged" "[ '$h0' = '$h1' ]"
  # no 'incsearch': nothing is previewed, nothing moves
  lua_cmd 'vim.o.incsearch = false'
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  settle_cap "$WORK/c1_pv_base2.txt"
  r0="$(c1_pv_reveals)"
  type_text '/c1_l3'
  sleep 0.8
  cap > "$WORK/c1_pv_n.txt"
  c1_pv_same "search preview, with 'noincsearch' the screen does not move" "$WORK/c1_pv_base2.txt" "$WORK/c1_pv_n.txt"
  k Escape
  nv_sync
  r1="$(c1_pv_reveals)"
  holds "search preview, with 'noincsearch' no view is set (reveals $r0, then $r1)" "[ '$r0' != nil ] && [ '$r0' = '$r1' ]"
  lua_cmd 'vim.o.incsearch = true'
  # a match in sight, from the top: the view is the one Neovim keeps, the border and the count stay
  k gg
  top_view "search preview, gg" "$TOP" command 1
  settle_cap "$WORK/c1_pv_top.txt"
  r0="$(c1_pv_reveals)"
  type_text '/c1_l2'
  sleep 0.8
  cap > "$WORK/c1_pv_t.txt"
  c1_pv_same "search preview, /c1_l2 from line 1: the view stays, the border on row 1" "$WORK/c1_pv_top.txt" "$WORK/c1_pv_t.txt"
  k Escape
  nv_sync
  r1="$(c1_pv_reveals)"
  holds "search preview, /c1_l2 from line 1 sets no view (reveals $r0, then $r1)" "[ '$r0' != nil ] && [ '$r0' = '$r1' ]"
  # the border a scroll key hid stays hidden: the preview leaves that view alone
  k gg; k C-e
  top_view "search preview, <C-e> at the top hides the border" "$BARE" command 1 0
  settle_cap "$WORK/c1_pv_bare.txt"
  r0="$(c1_pv_reveals)"
  type_text '/c1_l2'
  sleep 0.8
  cap > "$WORK/c1_pv_h.txt"
  c1_pv_same "search preview, /c1_l2 after gg and <C-e>: the border a scroll key hid stays hidden" "$WORK/c1_pv_bare.txt" "$WORK/c1_pv_h.txt"
  k Escape
  nv_sync
  r1="$(c1_pv_reveals)"
  holds "search preview, /c1_l2 after gg and <C-e> sets no view (reveals $r0, then $r1)" "[ '$r0' != nil ] && [ '$r0' = '$r1' ]"
  # a short window: the match stays on the screen, the border is not asked for what does not fit
  k gg
  tmux resize-window -t "=$S:" -x 80 -y 8
  wait_screen "len(lines) <= 9 and 'top.ipynb' in lines[6]" 3 || fail_later "the terminal never showed nvim at 8 rows"
  k G
  nv_sync
  type_text '/c1_l6'
  wait_screen "any('c1_l6 = 6' in l for l in lines)" 3
  cap > "$WORK/c1_pv_small.txt"
  check_cap "search preview, at 80x8 /c1_l6 from G keeps c1_l6 on the screen" "$WORK/c1_pv_small.txt" "any('c1_l6 = 6' in l for l in lines)"
  k Escape
  nv_sync
  tmux resize-window -t "=$S:" -x 100 -y 20
  wait_screen "len(lines) >= 20 and 'top.ipynb' in lines[18]" 3 || fail_later "the terminal never showed nvim at 20 rows again"
  # LazyVim's 'scrolloff' of 4: the border is asked for only as far as the match keeps its lines below it
  lua_cmd 'vim.o.scrolloff = 4'
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  type_text '/c1_l3'
  wait_screen "$TOPB" 3
  cap > "$WORK/c1_pv_so.txt"
  check_cap "search preview, with 'scrolloff' 4 /c1_l3 from G: the border on row 1, the command line the pattern" \
    "$WORK/c1_pv_so.txt" "$TOPB and '/c1_l3' in lines[19]"
  k Escape
  nv_sync
  tmux resize-window -t "=$S:" -x 80 -y 8
  wait_screen "len(lines) <= 9 and 'top.ipynb' in lines[6]" 3 || fail_later "the terminal never showed nvim at 8 rows"
  k G
  nv_sync
  type_text '/c1_l6'
  wait_screen "any('c1_l6 = 6' in l for l in lines)" 3
  cap > "$WORK/c1_pv_so8.txt"
  check_cap "search preview, at 80x8 with 'scrolloff' 4 /c1_l6 from G keeps c1_l6 on the screen" \
    "$WORK/c1_pv_so8.txt" "any('c1_l6 = 6' in l for l in lines)"
  k Escape
  nv_sync
  tmux resize-window -t "=$S:" -x 100 -y 20
  wait_screen "len(lines) >= 20 and 'top.ipynb' in lines[18]" 3 || fail_later "the terminal never showed nvim at 20 rows again"
  lua_cmd 'vim.o.scrolloff = 0'
  # typed in the edit box of the last cell, which is where a search is typed while editing
  k G
  k Enter
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  settle_cap "$WORK/c1_pv_base3.txt"
  type_text '/c1_l3'
  wait_screen "$TOPB" 3
  cap > "$WORK/c1_pv_e.txt"
  check_cap "search preview, /c1_l3 typed in the edit box of the last cell: the border on row 1, the command line the pattern" \
    "$WORK/c1_pv_e.txt" "$TOPB and '/c1_l3' in lines[19]"
  k Escape
  nv_sync
  settle_cap "$WORK/c1_pv_esc3.txt"
  c1_pv_same "search preview, Esc in the edit box gives back the screen of before the /" "$WORK/c1_pv_base3.txt" "$WORK/c1_pv_esc3.txt"
  k Escape
  nv_sync
  # a pattern left in the command line: the view is set once, not on every redraw
  k G
  nv_sync
  wait_screen "'c1_l1 = 1' not in text" 3
  r0="$(c1_pv_reveals)"
  type_text '/c1_l3'
  sleep 1
  k Escape
  nv_sync
  r1="$(c1_pv_reveals)"
  holds "search preview, /c1_l3 left alone for 1 s sets the view at most twice (reveals $r0, then $r1)" \
    "[ '$r0' != nil ] && [ '$r1' != nil ] && [ \$(( $r1 - $r0 )) -le 2 ]"
  quit_nb
}
case_1() {
  nbgen hdr "$WORK/hdr.ipynb"; nbgen mdfirst "$WORK/mdfirst.ipynb"
  rm -rf "$WORK/state"
  local n
  for n in 1 2 3; do
    open_nb hdr.ipynb 100 30 'h1 = 1'
    wait_screen "'╭' in lines[0] and '#1' in lines[0]" 3
    cap > "$WORK/c1_a$n.txt"
    check_cap "open $n: row 1 is the first cell's top border and its number" \
      "$WORK/c1_a$n.txt" "'╭' in lines[0] and '#1' in lines[0]"
    check_cap "open $n: row 2 is the first source line" "$WORK/c1_a$n.txt" "'h1 = 1' in lines[1]"
    sleep 1.5
    cap > "$WORK/c1_b$n.txt"
    check_cap "open $n: 1.5 s later row 1 is still the top border" \
      "$WORK/c1_b$n.txt" "'╭' in lines[0] and '#1' in lines[0]"
    check_cap "open $n: 1.5 s later row 2 is still the first source line" \
      "$WORK/c1_b$n.txt" "'h1 = 1' in lines[1]"
    quit_nb
  done

  open_nb mdfirst.ipynb 100 30 'Title'
  k Enter
  wait_screen "'╭' in lines[0] and '# Title' in lines[1]" 3
  cap > "$WORK/c1_m.txt"
  check_cap "entering a markdown first cell: row 1 is the edit box's top border" \
    "$WORK/c1_m.txt" "'╭' in lines[0]"
  check_cap "entering a markdown first cell: row 2 is its first source line" \
    "$WORK/c1_m.txt" "'# Title' in lines[1]"
  sleep 1.5
  cap > "$WORK/c1_m2.txt"
  check_cap "entering a markdown first cell: 1.5 s later the border is still there" \
    "$WORK/c1_m2.txt" "'╭' in lines[0] and '# Title' in lines[1]"
  quit_nb

  nbgen top "$WORK/top.ipynb"; nbgen toplong "$WORK/toplong.ipynb"
  local TOP="'╭' in lines[0] and 'c1_l1 = 1' in lines[1]"
  open_nb top.ipynb 100 20 'c1_l1 = 1'
  render_quiet
  top_view "open" "$TOP" command 1
  k G; k gg
  top_view "command mode, G then gg" "$TOP" command 1
  k G; k k k k k k k k k k   # nine keys k: from the last cell to the first
  top_view "command mode, G then k up to the first cell" "$TOP" command 1
  k G; k /c1_l3 Enter
  top_view "command mode, a search into the first cell" "$TOP" command 1
  k G; k :1 Enter
  top_view "command mode, :1" "$TOP" command 1
  k G; k Enter; k '[c' '[c' '[c' '[c' '[c' '[c' '[c' '[c' '[c'
  top_view "edit mode, [c up to the first cell" "$TOP" edit 1
  k Escape; k G; k Enter; k /c1_l3 Enter
  top_view "edit mode, a search jump into the first cell" "$TOP" edit 1
  k Escape; k G; k Enter; k :2 Enter
  top_view "edit mode, :2 into the first cell" "$TOP" edit 1
  k Escape
  # a view the user scrolled stays: the border scrolled off stays off when a
  # scroll key or a motion that moves no view comes back to line 1, until gg, k
  k gg
  local BARE="'c1_l1 = 1' in lines[0]"
  k C-e
  top_view "<C-e> at the top scrolls the border off" "$BARE" command 1 0
  k C-e
  nv_sync
  wait_screen "'c1_l2 = 2' in lines[0]" 3 || fail_later "a second <C-e>: row 1 is not the second line"
  k C-y
  top_view "<C-y> back to line 1 stays on it, no more than the key asked" "$BARE" command 1 0
  k j
  top_view "j to the next cell moves no view, and brings no border" "$BARE" command 2 0
  tmux resize-window -t "=$S:" -x 100 -y 21
  wait_screen "len(lines) >= 21" 3
  render_quiet
  top_view "a taller window, which scrolls no text, brings no border" "$BARE" command 2 0
  tmux resize-window -t "=$S:" -x 100 -y 20
  wait_screen "len(lines) <= 21" 3
  render_quiet
  k Enter; k '[c'
  top_view "[c into the first cell with the border scrolled off brings it back" "$TOP" edit 1
  k Escape; k C-e; k j
  k k
  top_view "k back to the first cell brings the border" "$TOP" command 1
  k C-e
  k gg
  top_view "gg with the border scrolled off brings it back" "$TOP" command 1
  # zz, z. and zt near the top leave the view on line 1 and drop the rows above
  # it, Neovim's own rule, which moves no topline, only topfill: they come back.
  # zt on line 1 keeps the border too, as the cell starts at it; <C-e> is the key
  # that scrolls it off. n mapped to nzzzv, a mapping many setups have, is a
  # search and a zz
  k z z
  top_view "zz on the first line" "$TOP" command 1
  k z .
  top_view "z. on the first line" "$TOP" command 1
  k z t
  top_view "zt on the first line: the cell starts at its border" "$TOP" command 1
  k Enter; k j j; k z z
  top_view "edit mode, zz on line 3" "$TOP" edit 1
  k Escape
  nv_sync
  lua_cmd 'vim.keymap.set("n", "n", "nzzzv")'
  k /c1_l Enter; k n
  top_view "n mapped to nzzzv, between matches in the first cell" "$TOP" command 1
  lua_cmd 'vim.keymap.del("n", "n")'
  # Enter on a code first cell with its border scrolled off: the edit box brings
  # it back, as it does on a markdown first cell
  k gg; k C-e
  top_view "<C-e> on the first line again" "$BARE" command 1 0
  k Enter
  top_view "Enter on a code first cell with the border scrolled off brings it back" "$TOP" edit 1
  # a window made shorter keeps its cursor line by cutting the rows above line
  # 1 or by leaving the top, and made taller again it comes back to line 1 short
  # of them: they come back. First with no key between, the terminal made
  # shorter than the cell's six lines and its border, then taller again (each
  # time once nvim drew the new size: its status line is the window's last row)
  k G
  top_view "G in the first cell's edit box" "$TOP" edit 1
  c1_resize
  top_view "the terminal made shorter and taller again, with no key between" "$TOP" edit 1
  # rows a scroll key hid at line 1 stay hidden through a resize; rows a scroll
  # key brought all back come back after it
  k C-e
  top_view "<C-e> in the edit box on its last line" "$BARE" edit 1 0
  c1_resize
  top_view "<C-e>, then the same resizes: the rows the key hid stay hidden" "$BARE" edit 1 0
  k C-y
  top_view "<C-y> back to all the rows" "$TOP" edit 1
  c1_resize
  top_view "<C-y> back to all the rows, then the same resizes" "$TOP" edit 1
  # a key that moves the view sideways only (zl with 'nowrap') moves no view up
  # or down: rows a scroll key hid stay hidden
  k C-e
  lua_cmd 'vim.wo.wrap = false'
  k z l
  top_view "zl with 'nowrap' after <C-e>: the rows the key hid stay hidden" "'╭' not in lines[0]" edit 1 0
  k z h
  lua_cmd 'vim.wo.wrap = true'
  k Escape
  # and :copen, then :cclose, from the second cell; gg brought the rows back
  # first, which ends what <C-e> hid
  k gg; k j
  top_view "j to the second cell, the view at the top" "$TOP" command 2
  k ":copen" Enter; k C-w k; k ":cclose" Enter
  top_view ":copen, then :cclose" "$TOP" command 2
  # scroll keys that leave the top hide nothing at line 1: a taller window that
  # brings the view back to line 1 by Neovim's own rule brings the rows too
  k gg
  k C-e C-e C-e; k L
  tmux resize-window -t "=$S:" -x 100 -y 30
  wait_screen "len(lines) >= 30 and 'top.ipynb' in lines[28]" 3 || fail_later "the terminal never showed nvim at 30 rows"
  top_view "<C-e> three times, L, then a taller window back at line 1" "$TOP" command 2
  tmux resize-window -t "=$S:" -x 100 -y 20
  wait_screen "len(lines) <= 21 and 'top.ipynb' in lines[18]" 3 || fail_later "the terminal never showed nvim at 20 rows again"
  # a notebook shown again in its window after another buffer gets back the
  # rows above line 1, as on open: Neovim keeps only the cursor of the visit
  k gg
  k ":enew" Enter; nv_sync
  k ":e #" Enter
  top_view ":enew, then :e # back to the notebook" "$TOP" command 1
  # CTRL-X CTRL-E and CTRL-X CTRL-Y scroll in insert and Replace mode, one line a
  # press, and go on scrolling with CTRL-E and CTRL-Y while that submode lasts
  # (i_CTRL-X_CTRL-E): a scroll key, so the rows above line 1 stay where it
  # leaves them, in the edit box as in command mode. Each read is a new CTRL-X:
  # the first key after it, then the ones after the first, reach line 1 short
  # of the rows
  lua_cmd "$INS_MAP"
  k Enter; k gg; k j j j; k i
  ins_view "insert mode in the first cell's edit box" "$TOP" 1 1 i 4
  k C-x C-e
  ins_view "insert mode, CTRL-X CTRL-E scrolls the border off" "$BARE" 0 1 i 4
  k C-x C-e C-e
  ins_view "insert mode, CTRL-X CTRL-E CTRL-E scrolls two more lines" "'c1_l3 = 3' in lines[0]" 0 3 i 4
  k C-x C-y C-y
  ins_view "insert mode, CTRL-X CTRL-Y CTRL-Y back to line 1 stops there" "$BARE" 0 1 i 4
  k C-x C-y
  ins_view "insert mode, CTRL-X CTRL-Y back to all the rows" "$TOP" 1 1 i 4
  k Escape; k R
  k C-x C-e
  ins_view "Replace mode, CTRL-X CTRL-E scrolls the border off" "$BARE" 0 1 R 4
  k C-x C-y
  ins_view "Replace mode, CTRL-X CTRL-Y back to all the rows" "$TOP" 1 1 R 4
  k Escape
  top_view "Esc after CTRL-X CTRL-Y" "$TOP" edit 1
  quit_nb

  c1_preview

  open_nb toplong.ipynb 100 20 'c1_l1 = 1'
  render_quiet
  k Enter
  top_view "a long first cell: Enter" "$TOP" edit 1
  k G; k gg
  top_view "a long first cell, edit box: G then gg" "$TOP" edit 1
  k G
  # one key k for each of the 59 lines above the last
  k $(printf 'k %.0s' $(seq 1 59))
  top_view "a long first cell, edit box: G then k up to line 1" "$TOP" edit 1
  k G; k :1 Enter
  top_view "a long first cell, edit box: :1" "$TOP" edit 1
  quit_nb

  # two notebooks side by side, each with its own rows above line 1 (the table
  # of mdlong renders seven, toplong's code cell has its border): a motion in one
  # window brings that notebook's own count, and the other notebook leaves the
  # window alone. :vsplit puts mdlong on the left, toplong stays on the right,
  # from column 82
  nbgen mdlong "$WORK/mdlong.ipynb"
  open_nb toplong.ipynb 160 30 'c1_l1 = 1'
  render_quiet
  k ":vsplit $WORK/mdlong.ipynb" Enter
  wait_screen "'┌' in lines[0][:80]" 10
  render_quiet
  k C-w l
  nv_sync
  k Enter; k G; k gg
  top_view "two notebooks side by side, the code one's edit box: G then gg" \
    "'╭' in lines[0][81:] and 'c1_l1 = 1' in lines[1][81:] and '┌' in lines[0][:80]" edit 1
  quit_nb
}

# The row under a cell's last code line is a blank row inside the frame: the
# left border in the gutter's border column, the right one in the window's
# last column, and, under the selected cell, the far-left bar, then the bottom
# border. It is a virtual row of its own under the last line, the first of the
# rows hanging there (so it follows the last line as one is added), and not a
# row that covers the gutter: the statuscolumn draws its bar and left border,
# live, which is what lets j and k move the bar with no render.
# SP_CHECK defines sp(bar) (that row, with or without the bar) and
# spacer_under(src, bar): "" when the row under the only row holding src is
# sp(bar) and the one under it the bottom border, read in the window's rows
# when the capture has them (settle_win).
SP_CHECK='
W = 100
def sp(bar):
    return ("▌" if bar else " ") + " " * 4 + "│" + " " * (W - 7) + "│"
def spacer_under(src, bar):
    rows = win if win is not None else lines
    hits = [i for i, l in enumerate(rows) if src in l]
    if len(hits) != 1:
        return "%r is on %d rows" % (src, len(hits))
    i = hits[0]
    nxt = rows[i + 1].ljust(W) if i + 1 < len(rows) else ""
    foot = rows[i + 2] if i + 2 < len(rows) else ""
    if nxt != sp(bar):
        return "the row after %r is %r, want %r" % (src, nxt, sp(bar))
    if not foot.startswith(" " * 5 + "╰"):
        return "the row under the blank row is %r, want the bottom border" % foot
    return ""
'
case_2() {
  nbgen sp "$WORK/sp.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb sp.ipynb 100 40 "zz'"
  # which Neovim this ran on, for the log
  lua_cmd '__rec("version " .. tostring(vim.version()))'
  echo "nvim $(grep '^version ' "$WORK/rec" | tail -1 | cut -d' ' -f2)"
  win_rows
  settle_win "$WORK/c2_a.txt"
  # a: the selected cell's spacer has the bar, the others do not; the last
  # one is under a wrapped last line that is the buffer's last line
  check_py "cell 1 (selected): the blank row under its last code line has both borders and the bar, then the bottom border" \
    "$WORK/c2_a.txt" <<PY
$SP_CHECK
detail = spacer_under("s3 = 3", True)
ok = detail == ""
PY
  check_py "cell 2: the blank row under its last code line has both borders and no bar, then the bottom border" \
    "$WORK/c2_a.txt" <<PY
$SP_CHECK
detail = spacer_under("t1 = 1", False)
ok = detail == ""
PY
  check_py "cell 3: under a wrapped last line that ends the buffer, the blank row has both borders and no bar" \
    "$WORK/c2_a.txt" <<PY
$SP_CHECK
detail = spacer_under("zz'", False)
ok = detail == ""
PY

  # b: j and k move the bar, and no render runs for it
  render_quiet
  k j
  nv_sync
  settle_win "$WORK/c2_j.txt"
  lua_cmd '__rec("rn " .. require("jupynvim.notebook.render")._render_n)'
  check_py "j: the bar leaves the first cell's blank row for the second's" "$WORK/c2_j.txt" <<PY
$SP_CHECK
detail = spacer_under("s3 = 3", False) or spacer_under("t1 = 1", True)
ok = detail == ""
PY
  k k
  nv_sync
  settle_win "$WORK/c2_k.txt"
  lua_cmd '__rec("rn " .. require("jupynvim.notebook.render")._render_n)'
  check_py "k: the bar is back on the first cell's blank row" "$WORK/c2_k.txt" <<PY
$SP_CHECK
detail = spacer_under("s3 = 3", True) or spacer_under("t1 = 1", False)
ok = detail == ""
PY
  check_py "j and k render nothing: the render count is the same before and after" "$WORK/c2_k.txt" <<PY
n = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("rn ")][-3:]
ok = len(n) == 3 and n[0] == n[1] == n[2]
detail = "render counts (before j, after j, after k) %r" % n
PY

  # c: the blank row at the window's first row keeps both borders (the view
  # starts inside the rows under the cell's last line)
  lua_cmd 'vim.fn.winrestview({ topline = 1, topfill = 1 }) vim.cmd("normal! 4" .. string.char(5))'
  settle_win "$WORK/c2_top.txt"
  check_py "the blank row at the window's first row keeps its left border, right border and bar" "$WORK/c2_top.txt" <<PY
$SP_CHECK
row = win[0].ljust(W)
ok = row == sp(True)
detail = "row 1 is %r, want %r" % (row, sp(True))
PY
  lua_cmd 'vim.fn.winrestview({ topline = 1, topfill = 1, lnum = 1, col = 0 })'

  # d: another plugin's four virtual rows under the same line, at column 1, come
  # after the blank row and the border: they get no left border. They are
  # counted in the window's rows: the command line row under them holds the same
  # text here, an :echo of it, as a long command typed holds it on its last row
  # until the next command is drawn
  lua_cmd 'local row = vim.fn.search("^s3 = 3", "nw") - 1 vim.api.nvim_buf_set_extmark(0, vim.api.nvim_create_namespace("cbx"), row, 1, { virt_lines = { { { "D1" } }, { { "D2" } }, { { "D3" } }, { { "D4" } } } })'
  tmux send-keys -t "=$S:" -l ":echo 'D1 D2 D3 D4'"
  tmux send-keys -t "=$S:" Enter
  wait_screen "any(l.startswith('D1 D2 D3 D4') for l in lines[-3:])" 3 \
    || fail_later "case 2 d: the :echo never showed on the command line row"
  settle_win "$WORK/c2_d.txt"
  check_py "another plugin's rows under the line: the blank row is the same and none of its rows has a border in the left column" \
    "$WORK/c2_d.txt" <<PY
$SP_CHECK
detail = spacer_under("s3 = 3", True)
rows = [l for l in win if any(d in l for d in ("D1", "D2", "D3", "D4"))]
if not detail and len(rows) != 4:
    detail = "%d rows hold D1 to D4, want 4" % len(rows)
if not detail:
    bad = [l for l in rows if l[5:6] == "│"]
    detail = ("rows with a border in column 6: %r" % bad) if bad else ""
ok = detail == ""
PY
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx"), 0, -1)'

  # the screen a check reads after a command is the one nvim ends on: a row
  # another plugin rewrites every 25 ms for 0.6 s after the command, read once
  # the screen settled, holds its last text
  lua_cmd 'local ns, row, n, id = vim.api.nvim_create_namespace("cbx"), vim.fn.search("^t1 = 1", "nw") - 1, 0, nil local t = vim.uv.new_timer() t:start(0, 25, vim.schedule_wrap(function() n = n + 1 id = vim.api.nvim_buf_set_extmark(0, ns, row, 0, { id = id, virt_lines = { { { "step " .. n .. " of 24" } } } }) if n == 24 then t:stop() t:close() end end))'
  settle_win "$WORK/c2_late.txt"
  check_py "a row another plugin rewrites for 0.6 s after a command: the capture, taken once the screen settled, holds its last text" \
    "$WORK/c2_late.txt" <<PY
rows = [l for l in win if "step " in l]
ok = len(rows) == 1 and "step 24 of 24" in rows[0]
detail = "rows with a step: %r" % rows
PY
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx"), 0, -1)'

  # e: a wide 'numberwidth' narrows the text area, and the blank row's right
  # border stays in the window's last column
  lua_cmd '_G.__nw = vim.wo.numberwidth vim.wo.numberwidth = 9 local J = require("jupynvim.notebook") require("jupynvim.notebook.render").refresh_sync(J.get(0), vim.api.nvim_get_current_win()) __rec("textoff " .. vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff)'
  settle_win "$WORK/c2_nw.txt"
  check_py "numberwidth 9 (a text area narrower than the gutter's 7): the blank row's right border is still in column 100" \
    "$WORK/c2_nw.txt" <<PY
$SP_CHECK
hits = [i for i, l in enumerate(win) if "s3 = 3" in l]
row = win[hits[0] + 1] if len(hits) == 1 and hits[0] + 1 < len(win) else ""
off = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("textoff ")]
ok = (off == ["textoff 9"] and len(hits) == 1 and len(row) == W and row[-1] == "│" and row[5] == "│"
      and row[6:-1].strip() == "")
detail = "%r; the row after s3 = 3 is %r (%d cells), want both borders and nothing between" % (off, row, len(row))
PY
  lua_cmd 'vim.wo.numberwidth = _G.__nw local J = require("jupynvim.notebook") require("jupynvim.notebook.render").refresh_sync(J.get(0), vim.api.nvim_get_current_win())'
  settle_win "$WORK/c2_nw0.txt"
  check_py "back to the plain numberwidth: the blank row is as before" "$WORK/c2_nw0.txt" <<PY
$SP_CHECK
detail = spacer_under("s3 = 3", True)
ok = detail == ""
PY

  # f: a new last line in the edit box: the blank row is under it, not under s3
  k Enter
  k G
  k o
  type_text 's4 = 4'
  wait_screen "'INSERT' in text and any('s4 = 4' in l for l in lines)" 3
  settle_win "$WORK/c2_b.txt"
  check_py "a last line typed in insert mode: s4 follows s3 and the blank row, with the bar, follows s4" \
    "$WORK/c2_b.txt" <<PY
$SP_CHECK
detail = spacer_under("s4 = 4", True)
ok = detail == "" and "INSERT" in text
if detail == "":
    i = [n for n, l in enumerate(win) if "s3 = 3" in l][0]
    ok = ok and "s4 = 4" in win[i + 1]
    detail = detail or "s3 is followed by %r, in insert mode: %s" % (win[i + 1], "INSERT" in text)
PY
  k Escape
  nv_sync
  wait_screen "'INSERT' not in text and any('s4 = 4' in l for l in lines)" 3
  settle_win "$WORK/c2_c.txt"
  check_py "after Esc: s4 follows s3 and the blank row, with the bar, follows s4" "$WORK/c2_c.txt" <<PY
$SP_CHECK
detail = spacer_under("s4 = 4", True)
ok = detail == ""
if ok:
    i = [n for n, l in enumerate(win) if "s3 = 3" in l][0]
    ok = "s4 = 4" in win[i + 1]
    detail = "s3 is followed by %r" % win[i + 1]
PY

  # g: the blank row's interior has the window's own background. A window that
  # is not the current one is drawn with 'NormalNC', so a row painted with the
  # 'Normal' group would show as a band beside the source rows. A second Esc
  # leaves the edit box, so no cursor line paints the source row
  k Escape
  nv_sync
  lua_cmd '_G.__nbwin = vim.api.nvim_get_current_win() vim.cmd("hi Normal guibg=#202020") vim.cmd("hi NormalNC guibg=#101010") vim.cmd("leftabove vnew")'
  render_quiet
  lua_cmd 'local p = vim.fn.win_screenpos(_G.__nbwin) __rec("nbwin " .. p[2] .. " " .. vim.api.nvim_win_get_width(_G.__nbwin) .. " " .. tostring(vim.api.nvim_get_current_win() ~= _G.__nbwin))'
  settle_cap "$WORK/c2_g.txt" capen
  python3 -I - "$WORK/c2_g.txt" "$WORK/rec" <<PY || fail_later "case 2: the blank row's background is not the window's own (see above)"
$SGR_PARSE
import sys
rows = parse(sys.argv[1])
rec = [l for l in open(sys.argv[2]).read().split("\n") if l.startswith("nbwin ")][-1].split()
c0, w, other = int(rec[1]) - 1, int(rec[2]), rec[3]
hits = [i for i, r in enumerate(rows) if "s4 = 4" in text(r)[c0:]]
bad = 0
def ok(name, cond, why=""):
    global bad
    if not cond: bad += 1
    print(("ok " if cond else "FAIL ") + name + ("" if cond else "  " + why), file=sys.stdout if cond else sys.stderr)
ok("g: the notebook window is not the current one and the other window is on its left",
   other == "true" and c0 > 0, "nbwin %r" % rec)
ok("g: s4 = 4 is on one row of the notebook window", len(hits) == 1, str(hits))
if len(hits) == 1:
    src, sp = rows[hits[0]], rows[hits[0] + 1]
    # the cells between the text (the gutter is 7 cells, "s4 = 4" six more)
    # and the right border
    cols = range(c0 + 14, c0 + w - 1)
    bg = lambda row: sorted({dict(row[c][1]).get("bg") for c in cols})
    ok("g: the blank row under s4 = 4 has its two borders", text(sp)[c0 + 5] == "│" and text(sp)[c0 + w - 1] == "│",
       repr(text(sp)))
    ok("g: the source row's interior is the not-current window's background (NormalNC)",
       bg(src) == ["2;16;16;16"], "source row bg %r" % bg(src))
    ok("g: the blank row's interior has the same background as the source row's",
       bg(sp) == bg(src), "blank row bg %r, source row bg %r" % (bg(sp), bg(src)))
    # the rows under it: the bottom border, then the blank row between two cells
    gap = rows[hits[0] + 3]
    gap_bg = sorted({dict(gap[c][1]).get("bg") for c in range(c0, c0 + w)})
    ok("g: the row between two cells has the window's own background in all its cells",
       text(gap)[c0:].strip() == "" and gap_bg == bg(src), "row %r bg %r" % (text(gap)[c0:], gap_bg))
sys.exit(1 if bad else 0)
PY
  lua_cmd 'vim.cmd("quit") vim.cmd("colorscheme default")'
  quit_nb
}

# The right border sits in the window's last column of every row, unless text
# is there. The cell has eleven lines (see nbgen). 'linebreak' puts a word
# that does not fit the rest of a row on the next row, so e3 (a 202 cell word
# after "e3 = ") is a row of padding, two rows of the token and its end.
# RB_CHECK reads a capture of case 3's cell: cells(row) is the row
# as 80 display cells (a wide character is its glyph and an empty second
# cell), rows are all of them, eline(n) the screen rows of line eN (from the
# row holding "eN =" to the one before the next line's), spacer the row
# under the cell's last line and last(row) the 80th cell of a row.
RB_CHECK='
import re, unicodedata
W = 80
def cells(row):
    out = []
    for ch in row:
        out.append(ch)
        if unicodedata.east_asian_width(ch) in ("W", "F"):
            out.append("")
    return (out + [" "] * W)[:W]
rows = [cells(l) for l in lines]
def txt(i): return "".join(rows[i]).rstrip()
foot = [i for i, l in enumerate(lines) if l.startswith(" " * 5 + "╰")]
spacer = foot[0] - 1 if len(foot) == 1 else -1
firsts = {}
for n in range(1, 14):
    hit = [i for i, l in enumerate(lines[:spacer]) if re.search(r"(?<![0-9A-Za-z_])e%d ?=" % n, l)]
    if len(hit) == 1:
        firsts[n] = hit[0]
def eline(n):
    if n not in firsts:
        return []
    stop = firsts[n + 1] if n + 1 in firsts else spacer
    return list(range(firsts[n], stop))
def last(i): return rows[i][W - 1]
def nrow(n):
    # with nowrap each line is one row and e13 is right above the blank row;
    # for a capture scrolled sideways, where "eN = " is out of sight
    return spacer - 14 + n
def shown():
    return "\n".join("     %2d: %s" % (i + 1, txt(i)) for i in range(max(firsts.get(1, 0) - 1, 0), min(spacer + 2, len(rows))))
def need_lines(*ns):
    miss = [n for n in ns if not eline(n)]
    return ("lines %s not found, or the footer is not unique\n%s" % (miss, shown())) if miss else ""
'
# rb_always TAG FILE: the checks every capture of case 3 has to pass, the
# blank row under the cell and the rows that end in two borders
rb_always() {
  local tag="$1" file="$2"
  check_py "$tag: the blank row under the cell ends in the border in column 80" "$file" <<PY
$RB_CHECK
ok = spacer > 0 and last(spacer) == "│" and rows[spacer][5] == "│"
detail = "the row above the bottom border (row %d) is %r\n%s" % (spacer + 1, txt(spacer), shown())
PY
  check_py "$tag: no row ends in two borders" "$file" <<PY
$RB_CHECK
bad = [i + 1 for i, r in enumerate(rows) if "".join(r).rstrip().endswith("││")]
ok = not bad and spacer > 0
detail = "rows %s end in two borders\n%s" % (bad, shown())
PY
}

case_3() {
  nbgen rb "$WORK/rb.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rb.ipynb 80 60 "e10 = 2"
  lua_cmd '__rec("version " .. tostring(vim.version()))'
  echo "nvim $(grep '^version ' "$WORK/rec" | tail -1 | cut -d' ' -f2)"
  render_quiet
  # the width of a tab comes from the filetype plugin (4 on Neovim 0.12);
  # e8 counts it as 8
  lua_cmd 'vim.bo.tabstop = 8'
  settle_cap "$WORK/c3_a.txt"

  # a: each line against the last column
  check_py "e1 (73 cells, the text width): its last cell is the quote, not the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(1)
detail = need_lines(1) or ("e1 is %d rows, last cell %r\n%s" % (len(r), last(r[0]), shown()))
ok = not need_lines(1) and len(r) == 1 and last(r[0]) == "'"
PY
  check_py "e2 (72 cells): the border is in the last column, the quote before it" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(2)
ok = not need_lines(2) and len(r) == 1 and last(r[0]) == "│" and rows[r[0]][W - 2] == "'"
detail = need_lines(2) or ("e2 is %d rows, row 1 ends %r\n%s" % (len(r), txt(r[0]), shown()))
PY
  check_py "e3 (a 202 cell word after \"e3 = \"): a row of padding, two rows of the word, its end; only the word's rows end in text" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(3)
ok = (not need_lines(3) and len(r) == 4 and last(r[0]) == "│" and last(r[1]) == "c" and last(r[2]) == "c"
      and last(r[3]) == "│")
detail = need_lines(3) or ("e3 is %d rows, ends %r\n%s" % (len(r), [last(i) for i in r], shown()))
PY
  check_py "e4 (padded rows): every row ends in the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(4)
ok = not need_lines(4) and len(r) >= 3 and all(last(i) == "│" for i in r)
detail = need_lines(4) or ("e4 is %d rows, ends %r\n%s" % (len(r), [last(i) for i in r], shown()))
PY
  check_py "e5 (a dot in the last column): row 1 ends in the dot, row 2 in the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(5)
ok = not need_lines(5) and len(r) == 2 and last(r[0]) == "." and last(r[1]) == "│"
detail = need_lines(5) or ("e5 is %d rows, ends %r\n%s" % (len(r), [last(i) for i in r], shown()))
PY
  check_py "e6 (a wide character that fits): row 1's last two cells are that character, row 2 ends in the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(6)
ok = (not need_lines(6) and len(r) == 2 and rows[r[0]][W - 2] == "世" and rows[r[0]][W - 1] == ""
      and last(r[1]) == "│")
detail = need_lines(6) or ("e6 is %d rows, row 1 ends %r\n%s" % (len(r), txt(r[0])[-4:], shown()))
PY
  check_py "e7 (a wide character that does not fit): row 1 ends in the border, row 2 starts with the two wide characters" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(7)
ok = (not need_lines(7) and len(r) == 2 and last(r[0]) == "│" and last(r[1]) == "│"
      and "".join(rows[r[1]][6:]).lstrip(" ").startswith("世界"))
detail = need_lines(7) or ("e7 is %d rows, row 1 ends %r, row 2 is %r\n%s" % (len(r), txt(r[0])[-3:], txt(r[1]), shown()))
PY
  check_py "e8 (a tab, then 73 cells in all): its last cell is the quote, not the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(8)
ok = not need_lines(8) and len(r) == 1 and last(r[0]) == "'"
detail = need_lines(8) or ("e8 is %d rows, ends %r\n%s" % (len(r), txt(r[0])[-3:], shown()))
PY
  check_py "e9 and e10 (short lines): each ends in the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
ok = not need_lines(9, 10) and last(eline(9)[0]) == "│" and last(eline(10)[0]) == "│"
detail = need_lines(9, 10) or shown()
PY
  check_py "e11 (a token from the row start, three rows): rows 1 and 2 end in the token, the last row in the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(11)
ok = not need_lines(11) and len(r) == 3 and last(r[0]) == "k" and last(r[1]) == "k" and last(r[2]) == "│"
detail = need_lines(11) or ("e11 is %d rows, ends %r\n%s" % (len(r), [last(i) for i in r], shown()))
PY
  check_py "e12 (73 cells, a trailing space in the last one): the border covers the blank, the cell before it is text" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(12)
ok = not need_lines(12) and len(r) == 1 and last(r[0]) == "│" and rows[r[0]][W - 2] == "m"
detail = need_lines(12) or ("e12 is %d rows, row 1 ends %r\n%s" % (len(r), txt(r[0])[-3:], shown()))
PY
  check_py "e13 (a string of Chinese): the padded row and the row a filler ends have the border, the two full rows end in text, the last row in the border" "$WORK/c3_a.txt" <<PY
$RB_CHECK
r = eline(13)
ok = (not need_lines(13) and len(r) == 5 and last(r[0]) == "│" and last(r[1]) == "│"
      and rows[r[2]][W - 2] not in ("", " ") and last(r[2]) == "" and rows[r[3]][W - 2] not in ("", " ")
      and last(r[3]) == "" and last(r[4]) == "│")
detail = need_lines(13) or ("e13 is %d rows\n%s" % (len(r), shown()))
PY
  check_py "every source row of the cell ends in the border, except the rows of e1, e3, e5, e6, e8, e11 and e13 named above" "$WORK/c3_a.txt" <<PY
$RB_CHECK
text_rows = set()
if not need_lines(1, 3, 5, 6, 8, 11, 13):
    text_rows = {eline(1)[0], eline(3)[1], eline(3)[2], eline(5)[0], eline(6)[0], eline(8)[0],
                 eline(11)[0], eline(11)[1], eline(13)[2], eline(13)[3]}
src = range(firsts.get(1, 0), spacer)
bad = [i + 1 for i in src if i not in text_rows and last(i) != "│"]
ok = len(text_rows) == 10 and not bad
detail = "rows %s do not end in the border\n%s" % (bad, shown())
PY
  rb_always "open" "$WORK/c3_a.txt"

  # b: an inlay-style hint that fills e9's row, added and removed with no render
  lua_cmd '__rec("rn " .. require("jupynvim.notebook.render")._render_n)'
  lua_cmd 'vim.api.nvim_buf_set_extmark(0, vim.api.nvim_create_namespace("cbh"), vim.fn.search("^e9 = 1", "nw") - 1, 6, { virt_text = { { string.rep("H", 67), "Comment" } }, virt_text_pos = "inline" })'
  settle_cap "$WORK/c3_h.txt"
  check_py "an inline hint makes e9 exactly as wide as the row: it ends in the hint, not the border" "$WORK/c3_h.txt" <<PY
$RB_CHECK
r = eline(9)
ok = not need_lines(9) and len(r) == 1 and last(r[0]) == "H"
detail = need_lines(9) or ("e9 is %d rows, ends %r\n%s" % (len(r), txt(r[0])[-3:], shown()))
PY
  rb_always "with the hint" "$WORK/c3_h.txt"
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbh"), 0, -1)'
  settle_cap "$WORK/c3_h0.txt"
  check_py "the hint removed: e9 ends in the border again" "$WORK/c3_h0.txt" <<PY
$RB_CHECK
r = eline(9)
ok = not need_lines(9) and len(r) == 1 and last(r[0]) == "│" and rows[r[0]][W - 2] == " "
detail = need_lines(9) or ("e9 ends %r\n%s" % (txt(r[0])[-3:], shown()))
PY
  rb_always "the hint removed" "$WORK/c3_h0.txt"
  lua_cmd '__rec("rn " .. require("jupynvim.notebook.render")._render_n)'
  check_py "adding and removing the hint ran no render" "$WORK/c3_h0.txt" <<PY
n = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("rn ")][-2:]
ok = len(n) == 2 and n[0] == n[1]
detail = "render counts (before the hint, after its removal) %r" % n
PY

  # c: smoothscroll with the top line scrolled by one screen row: the rows
  # above the first drawn one get no border to stack on it
  lua_cmd 'vim.wo.smoothscroll = true local L = vim.fn.search("^e3 = ", "nw") vim.fn.winrestview({ topline = L, topfill = 0, lnum = L, col = 0 }) vim.cmd("normal! " .. string.char(5))'
  settle_cap "$WORK/c3_s3.txt"
  check_py "smoothscroll, e3 at the top and scrolled one row: the top row ends in the token and no row ends in two borders" \
    "$WORK/c3_s3.txt" <<PY
$RB_CHECK
bad = [i + 1 for i, r in enumerate(rows) if "".join(r).rstrip().endswith("││")]
ok = last(0) == "c" and not bad
detail = "row 1 is %r, rows ending in two borders: %s" % (txt(0), bad)
PY
  lua_cmd 'local L = vim.fn.search("^e4 = ", "nw") vim.fn.winrestview({ topline = L, topfill = 0, skipcol = 0, lnum = L, col = 0 }) vim.cmd("normal! " .. string.char(5))'
  settle_cap "$WORK/c3_s4.txt"
  check_py "smoothscroll, e4 at the top and scrolled one row: the top row ends in one border, and no row in two" \
    "$WORK/c3_s4.txt" <<PY
$RB_CHECK
bad = [i + 1 for i, r in enumerate(rows) if "".join(r).rstrip().endswith("││")]
ok = last(0) == "│" and not bad and last(spacer) == "│"
detail = "row 1 is %r, rows ending in two borders: %s, spacer row %r" % (txt(0), bad, txt(spacer))
PY
  # the first shown row of e13 starts at the character that moved: Neovim
  # draws it from the filler's column, and its rows keep their borders
  lua_cmd 'local L = vim.fn.search("^e13 = ", "nw") vim.fn.winrestview({ topline = L, topfill = 0, skipcol = 0, lnum = L, col = 0 }) vim.cmd("normal! " .. string.rep(string.char(5), 2))'
  settle_cap "$WORK/c3_s13.txt"
  check_py "smoothscroll, e13 at the top and scrolled two rows, to the character that moved: two full rows, then the last row in the border" \
    "$WORK/c3_s13.txt" <<PY
$RB_CHECK
bad = [i + 1 for i, r in enumerate(rows) if "".join(r).rstrip().endswith("││")]
ok = spacer == 3 and last(0) == "" and last(1) == "" and last(2) == "│" and not bad and last(spacer) == "│"
detail = "rows 1 to 3 are %r, spacer row %d, rows ending in two borders: %s\n%s" % ([txt(i) for i in range(3)], spacer + 1, bad, shown())
PY
  lua_cmd 'vim.cmd("normal! " .. string.char(5))'
  settle_cap "$WORK/c3_s13b.txt"
  check_py "and one row on: a full row, then the last row in the border" "$WORK/c3_s13b.txt" <<PY
$RB_CHECK
ok = spacer == 2 and last(0) == "" and last(1) == "│" and last(spacer) == "│"
detail = "rows 1 and 2 are %r, spacer row %d\n%s" % ([txt(i) for i in range(2)], spacer + 1, shown())
PY
  lua_cmd 'vim.wo.smoothscroll = false vim.fn.winrestview({ topline = 1, topfill = 1, skipcol = 0, lnum = 1, col = 0 })'

  # d: nowrap: a line is one row, cut at the window's edge
  lua_cmd 'vim.cmd("setlocal nowrap")'
  settle_cap "$WORK/c3_nw.txt"
  check_py "nowrap: e1 and e3 end in text, e2 and e12 (a blank at the window's edge) in the border" "$WORK/c3_nw.txt" <<PY
$RB_CHECK
ok = (not need_lines(1, 2, 3, 12) and len(eline(1)) == 1 and len(eline(3)) == 1
      and last(eline(1)[0]) == "'" and last(eline(3)[0]) == "c" and last(eline(2)[0]) == "│"
      and last(eline(12)[0]) == "│")
detail = need_lines(1, 2, 3, 12) or shown()
PY
  rb_always "nowrap" "$WORK/c3_nw.txt"
  lua_cmd 'vim.api.nvim_win_set_cursor(0, { vim.fn.search("^e3 = ", "nw"), 0 }) vim.cmd("normal! 20zl")'
  settle_cap "$WORK/c3_zl.txt"
  check_py "nowrap scrolled 20 columns: e1 and e2 now end short of the edge and have the border, e3 still ends in text" \
    "$WORK/c3_zl.txt" <<PY
$RB_CHECK
seen = [txt(nrow(n))[7:30] for n in (1, 2, 3)] if spacer > 11 else []
ok = (spacer > 11 and "aaaa" in seen[0] and "bbbb" in seen[1] and "cccc" in seen[2]
      and last(nrow(1)) == "│" and last(nrow(2)) == "│" and last(nrow(3)) == "c")
detail = "rows of e1 to e3 read %r, ends %r\n%s" % (seen, [last(nrow(n)) for n in (1, 2, 3)] if spacer > 11 else [], shown())
PY
  rb_always "nowrap scrolled 20 columns" "$WORK/c3_zl.txt"
  lua_cmd 'vim.cmd("setlocal wrap") vim.fn.winrestview({ topline = 1, topfill = 1, leftcol = 0, lnum = 1, col = 0 })'
  settle_cap "$WORK/c3_w.txt"
  check_py "wrap again: e1 ends in the quote and e3's last row in the border, as at the open" "$WORK/c3_w.txt" <<PY
$RB_CHECK
ok = (not need_lines(1, 3) and last(eline(1)[0]) == "'" and len(eline(3)) == 4
      and last(eline(3)[3]) == "│")
detail = need_lines(1, 3) or shown()
PY
  rb_always "wrap again" "$WORK/c3_w.txt"
  quit_nb
}

# One blank row between a cell's bottom border and its first output, whatever
# the output is: a stream (text lines in the buffer, behind a concealed
# marker line), an image and a widget (virtual rows under the border).
# The rows are read from a window tall enough for all four cells.
case_4() {
  nbgen gap "$WORK/gap.ipynb"
  rm -rf "$WORK/state"
  open_nb gap.ipynb 200 100 'plot()'
  wait_screen '(b := [i for i, l in enumerate(lines) if l.startswith(" " * 5 + "╰")]) and len(b) == 4 and any("\U0010EEEE" in l for l in lines[b[1]:b[2]]) and any("\U0010EEEE" in l for l in lines[b[3]:]) and any("IntSlider" in l and "w.IntSlider(" not in l for l in lines[b[2]:b[3]]) and any("out" in l for l in lines[b[0]:b[1]])' 30
  settle_cap "$WORK/c4.txt"
  check_py "each bottom border is followed by one blank row, then the cell's first output" "$WORK/c4.txt" <<'PY'
bots = [i for i, l in enumerate(lines) if l.startswith(" " * 5 + "╰")]
first = [("the stream", lambda l: "out" in l),
         ("the png", lambda l: PH in l),
         ("the IntSlider", lambda l: "IntSlider" in l and "w.IntSlider(" not in l),
         ("the Output widget's image", lambda l: PH in l)]
def blank(l):   # nothing but the selected cell's bar in the gutter
    return l.replace("\u258c", "").strip() == ""
def short(l):
    return repr(l if len(l) <= 70 else l[:70] + "...")
bad = []
if len(bots) != 4:
    bad.append("%d bottom borders, want 4" % len(bots))
for n, b in enumerate(bots[:4]):
    gap = lines[b + 1] if b + 1 < len(lines) else None
    out = lines[b + 2] if b + 2 < len(lines) else ""
    if gap is None or not blank(gap):
        bad.append("cell %d: the row under the bottom border is %s, want a blank row" % (n + 1, short(gap or "")))
    elif blank(out) or not first[n][1](out):
        bad.append("cell %d: the row after the blank row is %s, want %s" % (n + 1, short(out), first[n][0]))
ok = not bad
detail = "\n".join("     " + b for b in bad)
PY
  quit_nb
}

# A running cell paints its whole frame in the busy color. The right border of
# the rows between the first and last line is drawn in the color render_cell
# records for the cell; the blank row under the last line carries its two edges
# in the same color. SGR reads the colors of a capture taken with escapes, one
# attribute set per cell.
SGR_PARSE='
import re
def parse(path):
    # one list of (character, attributes) per row. The attributes carry over
    # from the end of a row to the start of the next: capture-pane does not
    # reset them at a line break, only where a cell differs from the one before
    rows, st = [], {}
    for line in open(path, encoding="utf-8").read().split("\n"):
        cells, pos = [], 0
        def put(seg):
            for ch in seg:
                cells.append((ch, tuple(sorted(st.items()))))
        for m in re.finditer(r"\x1b\[([0-9;:]*)m", line):
            put(line[pos:m.start()])
            p = m.group(1).split(";")
            i = 0
            while i < len(p):
                n = p[i] or "0"
                if n == "0":
                    st.clear()
                elif n in ("38", "48") and i + 1 < len(p):
                    k = 3 if p[i + 1] == "2" else 1
                    st["fg" if n == "38" else "bg"] = ";".join(p[i + 1:i + 2 + k])
                    i += 1 + k
                elif n in ("39", "49"):
                    st.pop("fg" if n == "39" else "bg", None)
                elif n.isdigit() and (30 <= int(n) <= 37 or 90 <= int(n) <= 97):
                    st["fg"] = n
                elif n.isdigit() and (40 <= int(n) <= 47 or 100 <= int(n) <= 107):
                    st["bg"] = n
                elif n in ("22", "23", "24", "25", "27", "28", "29"):
                    for a in (("1", "2") if n == "22" else (str(int(n) - 20),)):
                        st.pop("a" + a, None)
                else:
                    st["a" + n] = True
                i += 1
            pos = m.end()
        put(line[pos:])
        rows.append(cells)
    return rows
def text(row): return "".join(c for c, _ in row)
def fg(row, col):
    c, a = row[col]
    return (c, dict(a).get("fg"))
def find(rows, sub):
    hit = [r for r in rows if sub in text(r)]
    return hit[0] if len(hit) == 1 else None
def edges(path):
    # (middle row, blank row, footer) of the cell: the colors of the left
    # border (column 6), the right border (column 100) and the footer corner
    rows = parse(path)
    mid, foot = find(rows, "b1 = 1"), find(rows, "╰─")
    sl = [i for i, r in enumerate(rows) if "time.sleep" in text(r)]
    if mid is None or foot is None or len(sl) != 1:
        return None
    sp = rows[sl[0] + 1]
    return {"mid_l": fg(mid, 5), "mid_r": fg(mid, 99), "sp_l": fg(sp, 5), "sp_r": fg(sp, 99), "corner": fg(foot, 5)}
'
chk6() {   # chk6 IDLE BUSY DONE
  python3 -I - "$1" "$2" "$3" <<PY || fail_later "case 6: the colors do not hold (see above)"
$SGR_PARSE
import sys
idle, busy, done = (edges(p) for p in sys.argv[1:4])
bad = 0
def ok(name, cond, why=""):
    global bad
    if not cond: bad += 1
    print(("ok " if cond else "FAIL ") + name + ("" if cond else "  " + why), file=sys.stdout if cond else sys.stderr)
if None in (idle, busy, done):
    ok("case 6: every capture shows the cell, its blank row and its bottom border", False, str((idle, busy, done)))
    sys.exit(1)
names = {"mid_l": "a middle row's left border", "mid_r": "a middle row's right border",
         "sp_l": "the blank row's left border", "sp_r": "the blank row's right border"}
for key in ("mid_l", "mid_r", "sp_l", "sp_r"):
    ok("case 6: %s is a border glyph in every capture" % names[key],
       all(c[key][0] == "│" for c in (idle, busy, done)), str([c[key] for c in (idle, busy, done)]))
    ok("case 6: while running, %s has the color of the bottom border's corner" % names[key],
       busy[key][1] == busy["corner"][1] and busy["corner"][1] is not None, "%s, corner %s" % (busy[key], busy["corner"]))
    ok("case 6: while running, %s is not its idle color" % names[key],
       busy[key][1] != idle[key][1], "idle %s, running %s" % (idle[key], busy[key]))
    ok("case 6: when the cell is done, %s has its idle color again" % names[key],
       done[key][1] == idle[key][1], "idle %s, done %s" % (idle[key], done[key]))
sys.exit(1 if bad else 0)
PY
}
case_6() {
  nbgen busy "$WORK/busy.ipynb"
  rm -rf "$WORK/state"
  open_nb busy.ipynb 100 30 'b1 = 1'
  wait_screen "any('╰' in l for l in lines)" 10
  render_quiet
  settle_cap "$WORK/c6_idle.txt" cape
  k ":JupynvimRunCell" Enter
  wait_screen "bool(__import__('re').search(r'\[\*\] ● \d+\.\ds', text))" 30 \
    || { fail_later "case 6: the cell never showed [*] with a live time"; quit_nb; return; }
  cape > "$WORK/c6_busy.txt"
  wait_screen "'✓' in text" 40 || { fail_later "case 6: the cell never showed ✓"; quit_nb; return; }
  settle_cap "$WORK/c6_done.txt" cape
  chk6 "$WORK/c6_idle.txt" "$WORK/c6_busy.txt" "$WORK/c6_done.txt"
  quit_nb
}

# Edit mode confines the motions to the edited cell, and the cursor goes the
# same rows as it did before the box got its blank row: a motion moves it from
# line to line inside the cell, and the screen row it lands on is the line's
# offset from the cell's first line (no virtual row sits between two lines of
# a cell). NAV_REC records, after each key, "nav LINE:ROW:MODE CONCEAL FIRST
# LAST": the cursor line, its screen row counted from the first line of cell 3,
# the cell mode, 'conceallevel' and 'concealcursor', and the first and last
# line of cell 3 (the buffer's, 1-based; lines 14 to 17: a separator follows
# each cell above it and cell 2 has a marker line and two output lines).
# NAV_GOLD is what gg, j, j, j, j, G, k, gg, k record there, taken from the
# tree before the box had the blank row, where the same keys ran: the blank
# row changes nothing the cursor does.
NAV_REC='local CM = require("jupynvim.notebook.cellmode") local b = vim.api.nvim_get_current_buf() local r = CM.ranges(b)[3] local f = r.start + 1 local l = vim.fn.line(".") __rec("nav " .. l .. ":" .. (vim.fn.screenpos(0, l, 1).row - vim.fn.screenpos(0, f, 1).row) .. ":" .. CM.mode(b) .. " " .. vim.wo.conceallevel .. vim.wo.concealcursor .. " " .. f .. " " .. r.stop)'
NAV_GOLD='14:0:edit 15:1:edit 16:2:edit 17:3:edit 17:3:edit 17:3:edit 16:2:edit 14:0:edit 14:0:edit'
case_5() {
  nbgen nav "$WORK/nav.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb nav.ipynb 100 50 'c1_l1 = 1'
  render_quiet
  k j
  k j
  nv_sync
  lua_cmd "$NAV_REC"
  settle_cap "$WORK/c5_cmd.txt"
  k Enter
  nv_sync
  lua_cmd "$NAV_REC"
  settle_cap "$WORK/c5_0.txt"
  local n=1 keys
  for keys in gg j j j j G k gg k; do
    k "$keys"
    nv_sync
    lua_cmd "$NAV_REC"
    settle_cap "$WORK/c5_$n.txt"
    n=$((n + 1))
  done
  check_py "case 5: command mode shows cell 3 selected, edit mode starts on its first line, conceal as always" "$WORK/c5_cmd.txt" <<PY
rec = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("nav ")]
want_cmd = rec[0].split()[1].endswith(":command") if rec else False
first = rec[1].split() if len(rec) > 1 else []
f = int(first[3]) if len(first) == 5 else -1
on_first = rec and all(r.split()[1].startswith("%d:" % f) for r in rec[:2])
ok = len(rec) == 11 and want_cmd and len(first) == 5 and first[1].endswith(":edit") and first[2] == "2nc" and rec[0].split()[2] == "2nc" and bool(on_first)
detail = "records: %r" % rec[:3]
PY
  check_py "case 5: gg j j j j G k gg k put the cursor on the lines and rows of the list, all in cell 3, in edit mode" "$WORK/c5_cmd.txt" <<PY
rec = [l.split() for l in open("$WORK/rec").read().split("\n") if l.startswith("nav ")][2:]
got = [r[1] for r in rec]
f, last = (int(rec[0][3]), int(rec[0][4])) if rec else (0, 0)
rel = ["%d:%d:edit" % (f + d, d) for d in (0, 1, 2, 3, 3, 3, 2, 0, 0)]
inside = all(f <= int(x.split(":")[0]) <= last for x in got)
ok = len(rec) == 9 and got == "$NAV_GOLD".split() and got == rel and inside
detail = "got  %r\nwant %r\ngold %r\ncell 3 is lines %s to %s" % (got, rel, "$NAV_GOLD".split(), f, last)
PY
  check_py "case 5: conceallevel 2 and concealcursor nc after every key" "$WORK/c5_cmd.txt" <<PY
rec = [l.split() for l in open("$WORK/rec").read().split("\n") if l.startswith("nav ")]
ok = len(rec) == 11 and all(r[2] == "2nc" for r in rec)
detail = "conceal after each key: %r" % [r[2] for r in rec]
PY
  local f markers=0
  for f in "$WORK"/c5_*.txt; do
    if grep -qF -e 'jupynvim:cell-sep' -e 'jupynvim:out' "$f"; then markers=$((markers + 1)); echo "     a marker line shows in $f" >&2; fi
  done
  if [ "$markers" -eq 0 ] && [ "$(ls "$WORK"/c5_*.txt | wc -l)" -eq 11 ]; then
    echo "ok case 5: no screen of command mode or of the nine keys of edit mode shows a marker line"
  else
    fail_later "case 5: a marker line shows on the screen ($markers of 11 screens)"
  fi
  quit_nb
}

# A first markdown cell that is a table too wide for the window renders as
# virtual rows above line 1 (seven of them here). The view must show them from
# their first row, whenever the cell is shown rendered: on open, and again
# whenever a render brings them back in place of the edit box's one filler row,
# the box's top border (the view keeps the box's topfill 1 while the rendered
# rows come back): Esc, ]c, a click on another cell, a search jump. Each reading
# is "fill FILLER_ROWS_ABOVE_LINE_1 TOPFILL TOPLINE".
# c7_click TEXT: a left click on the first place TEXT shows
c7_click() {
  settle_cap "$WORK/c7_cl.txt"
  local at
  at="$(python3 -I - "$WORK/c7_cl.txt" "$1" <<'PY'
import sys
for r, l in enumerate(open(sys.argv[1], encoding="utf-8").read().split("\n")):
    if sys.argv[2] in l:
        print(r, l.index(sys.argv[2]))
        break
PY
)"
  set -- $at
  lua_cmd "vim.api.nvim_input_mouse('left', 'press', '', 0, $1, $2) vim.api.nvim_input_mouse('left', 'release', '', 0, $1, $2)"
}
case_7() {
  nbgen mdtable "$WORK/mdtable.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb mdtable.ipynb 100 30 'm1 = 1'
  wait_screen "'┌' in lines[0]" 3
  cap > "$WORK/c7_a.txt"
  lua_cmd 'local v = vim.fn.winsaveview() __rec("fill " .. require("jupynvim.notebook.render").fill_above(0, 1) .. " " .. v.topfill .. " " .. v.topline)'
  sleep 1.5
  cap > "$WORK/c7_b.txt"
  lua_cmd 'local v = vim.fn.winsaveview() __rec("fill " .. require("jupynvim.notebook.render").fill_above(0, 1) .. " " .. v.topfill .. " " .. v.topline)'
  check_cap "open: row 1 is the table's top corner" "$WORK/c7_a.txt" "'┌' in lines[0]"
  check_cap "open, 1.5 s later: row 1 is still the table's top corner" "$WORK/c7_b.txt" "'┌' in lines[0]"
  check_py "open: the view starts at the first filler row: topfill is the rows above line 1, and more than one" "$WORK/c7_a.txt" <<PY
rec = [l.split() for l in open("$WORK/rec").read().split("\n") if l.startswith("fill ")]
ok = len(rec) == 2 and all(r[1] == r[2] and int(r[1]) > 1 and r[3] == "1" for r in rec)
detail = "fill_above, topfill, topline (open, 1.5 s later): %r" % rec
PY
  k Enter
  wait_screen "'╭' in lines[0] and '| column number 0' in lines[1]" 3
  cap > "$WORK/c7_c.txt"
  check_cap "Enter: row 1 is the edit box's top border" "$WORK/c7_c.txt" "'╭' in lines[0]"
  check_cap "Enter: row 2 is the first source line" "$WORK/c7_c.txt" "'| column number 0' in lines[1]"
  k Escape
  wait_screen "'┌' in lines[0]" 3
  cap > "$WORK/c7_d.txt"
  lua_cmd 'local v = vim.fn.winsaveview() __rec("fill " .. require("jupynvim.notebook.render").fill_above(0, 1) .. " " .. v.topfill .. " " .. v.topline)'
  sleep 1.5
  cap > "$WORK/c7_e.txt"
  lua_cmd 'local v = vim.fn.winsaveview() __rec("fill " .. require("jupynvim.notebook.render").fill_above(0, 1) .. " " .. v.topfill .. " " .. v.topline)'
  check_cap "Esc: row 1 is the table's top corner again" "$WORK/c7_d.txt" "'┌' in lines[0]"
  check_cap "Esc, 1.5 s later: row 1 is still the table's top corner" "$WORK/c7_e.txt" "'┌' in lines[0]"
  check_py "Esc: topfill is the rows above line 1 again, and more than one, as on open" "$WORK/c7_e.txt" <<PY
rec = [l.split() for l in open("$WORK/rec").read().split("\n") if l.startswith("fill ")][2:]
ok = len(rec) == 2 and all(r[1] == r[2] and int(r[1]) > 1 and r[3] == "1" for r in rec)
detail = "fill_above, topfill, topline (after Esc, 1.5 s later): %r" % rec
PY
  local CORNER="'┌' in lines[0]" BOX="'╭' in lines[0] and '| column number 0' in lines[1]"
  k Enter
  top_view "Enter again" "$BOX" edit 1
  k ']c'
  top_view "]c out of the box" "$CORNER" edit 2
  k Escape
  top_view "]c out of the box, Esc in the next cell" "$CORNER" command 2
  k k
  top_view "]c out of the box, k back to the cell" "$CORNER" command 1
  k Enter
  top_view "Enter after k" "$BOX" edit 1
  c7_click 'm1 = 1'
  top_view "a click on the next cell" "$CORNER" edit 2
  k Escape; k k
  top_view "a click on the next cell, k back to the cell" "$CORNER" command 1
  k Enter
  top_view "Enter after the click" "$BOX" edit 1
  k /m1 Enter
  top_view "a search jump to the next cell" "$CORNER" edit 2
  k Escape; k k
  top_view "a search jump to the next cell, k back to the cell" "$CORNER" command 1
  # with three rows of the table scrolled off, a jump to the cell's line 1 moves
  # no view and goes through no reveal: the render goes from the four rows the
  # view has to the box's one (over what is left, Neovim would drop them to none)
  k j; k Enter; k C-e C-e C-e
  top_view "edit mode in the next cell, three rows scrolled off" "'┌' not in lines[0]" edit 2 4
  k '/column number 0' Enter
  top_view "a search jump to line 1 with three rows scrolled off" "$BOX" edit 1
  # reveal_first_border also runs from callbacks queued behind a render, behind
  # which the window or the buffer can go: it answers false at once, with no
  # error and without asking for the rows
  lua_cmd 'local C, R = require("jupynvim.notebook.cellmode"), require("jupynvim.notebook.render") local b = vim.api.nvim_create_buf(true, false) vim.api.nvim_buf_set_extmark(b, vim.api.nvim_create_namespace("c7"), 0, 0, { virt_lines = { { { "up" } } }, virt_lines_above = true }) local w = vim.api.nvim_open_win(b, false, { relative = "editor", row = 0, col = 0, width = 5, height = 2 }) vim.api.nvim_win_close(w, true) local n, f = 0, R.fill_above R.fill_above = function(...) n = n + 1 return f(...) end local o1, r1 = pcall(C.reveal_first_border, b, w, true) local n1 = n vim.api.nvim_buf_delete(b, { force = true }) local o2, r2 = pcall(C.reveal_first_border, b, vim.api.nvim_get_current_win(), true) R.fill_above = f __rec("rfb " .. table.concat({ tostring(o1), tostring(r1), n1, tostring(o2), tostring(r2), n - n1 }, " "))'
  check_py "reveal_first_border on a closed window and on a buffer that is gone answers false, raises nothing, asks for no rows" "$WORK/c7_e.txt" <<PY
rec = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("rfb ")]
ok = rec == ["rfb true false 0 true false 0"]
detail = "window: ok, answer, rows asked; buffer: ok, answer, rows asked: %r" % rec
PY
  # shown again after another buffer, the table's rows come back, all of them
  k Escape
  top_view "Esc in the first cell" "$CORNER" command 1
  k ":enew" Enter; nv_sync
  k ":e #" Enter
  top_view ":enew, then :e # back to the notebook" "$CORNER" command 1
  # a scroll key hid one row, then a window wide enough for the table renders it
  # on fewer rows than the view still holds (one): the view goes to all of them,
  # where Neovim would drop it to none and row 1 would be line 1
  k C-e
  top_view "<C-e> on the table" "'┌' not in lines[0]" command 1 6
  tmux resize-window -t "=$S:" -x 240 -y 30
  wait_screen "len(lines[0]) > 150" 3
  render_quiet
  top_view "a window wide enough for the table, which renders on fewer rows than the view held" "$CORNER" command 1
  quit_nb

  # a view scrolled down a long first cell keeps its line, with the cursor where
  # it was, when Esc brings the rows above line 1 back
  nbgen mdlong "$WORK/mdlong.ipynb"
  rm -f "$WORK/rec"
  open_nb mdlong.ipynb 100 30 'mdl1'
  render_quiet
  local KEEP='local v = vim.fn.winsaveview() __rec("keep " .. v.topline .. " " .. v.lnum .. " " .. v.col)'
  k Enter; k G
  lua_cmd "$KEEP"
  k Escape
  render_quiet
  lua_cmd "$KEEP"
  k Enter
  render_quiet
  lua_cmd "$KEEP"
  k gg; k C-e C-e
  lua_cmd "$KEEP"
  k Escape
  render_quiet
  lua_cmd "$KEEP"
  k Enter
  render_quiet
  lua_cmd "$KEEP"
  check_py "Esc and Enter keep a view scrolled down the cell and its cursor (G; <C-e> twice from the top)" "$WORK/c7_e.txt" <<PY
rec = [l.split()[1:] for l in open("$WORK/rec").read().split("\n") if l.startswith("keep ")]
ok = len(rec) == 6 and rec[0] == rec[1] == rec[2] and rec[3] == rec[4] == rec[5] and int(rec[0][0]) > 2 and rec[3][0] == "2"
detail = "topline, line, col after G, Esc, Enter, two <C-e>, Esc, Enter: %r" % rec
PY
  quit_nb
}

# rb_capture OFF ON: two captures of the same view, without the right border
# and with it. Nothing tells the screen rows of a wrapped line better than
# Neovim drawing them, so ON is read against OFF by rb_compare: every source row
# keeps its cells, and its last one is the border exactly where OFF has a blank.
rb_capture() {
  local off="$1" on="$2"
  lua_cmd '_G.__rb = require("jupynvim.notebook").get(0) _G.__rbs = _G.__rb._rborder _G.__rb._rborder = {} vim.cmd("redraw!")'
  settle_cap "$off"
  lua_cmd '_G.__rb._rborder = _G.__rbs vim.cmd("redraw!")'
  settle_cap "$on"
}
# With "filler" as the seventh a '>' in the last cell of the screen with no border is no text: it is the filler
# Neovim draws where a double-width character does not fit, and the border goes over it (a window whose text
# width leaves one cell over for a row of Chinese).
# With "dedup" as the sixth argument a row of text that repeats the row above it is dropped from both screens: a
# line Neovim counts wrong (case 19's tabs) is drawn by it a second time at the bottom of the window after a smooth
# scroll, with the border off as well as on (it is Neovim's own stale row, there with no mark of ours); it is no row
# of the page and the rows below it would be read a row off.
rb_compare() {
  local tag="$1" off="$2" on="$3" cols="$4" least="${5:-8}" dedup="${6:-}" filler="${7:-}"
  check_py "$tag: against the screen with no right border, every blank last cell has the border, text keeps its cell, nothing else moves" "$on" <<PY
import unicodedata
W = $cols
def cells(row):
    out = []
    for ch in row:
        out.append(ch)
        if unicodedata.east_asian_width(ch) in ("W", "F"):
            out.append("")
    return (out + [" "] * W)[:W]
def grid(path):
    return [cells(l) for l in open(path, encoding="utf-8").read().split("\n")]
off, on = grid("$off"), grid("$on")
def undup(g):
    out = []
    for r in g:
        if out and "$dedup" and "".join(r[6:W - 1]).strip() and r[:W - 1] == out[-1][:W - 1]:
            continue
        out.append(r)
    return out
if "$dedup":
    off, on = undup(off), undup(on)
src = [i for i, r in enumerate(off) if r[5] == "│" and r[W - 1] != "│"]
bad = []
for i in src:
    a, b = on[i], off[i]
    want = "│" if b[W - 1] == " " or ("$filler" and b[W - 1] == ">") else b[W - 1]
    if a[:W - 1] != b[:W - 1] or a[W - 1] != want:
        bad.append("row %d wants %r in the last cell\n       off %s\n       on  %s" % (i + 1, want, "".join(b), "".join(a)))
ok = len(src) >= $least and not bad
detail = "%d source rows\n     " % len(src) + "\n     ".join(bad[:8])
PY
}

# A tab that crosses a row end is drawn to the next tab stop, while Neovim's
# column functions pad it past the next row when the word after it does not
# fit: rows counted from those functions are off from there on.
case_8() {
  nbgen rbtab "$WORK/rbtab.ipynb"
  local cols ts line
  for cols in 80 50; do
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    open_nb rbtab.ipynb "$cols" 50 "tend = 1"
    render_quiet
    for ts in 8 4; do
      lua_cmd "vim.bo.tabstop = $ts vim.cmd('redraw!')"
      rb_capture "$WORK/c8_off.txt" "$WORK/c8_on.txt"
      rb_compare "$cols columns, tabstop $ts" "$WORK/c8_off.txt" "$WORK/c8_on.txt" "$cols"
      check_py "$cols columns, tabstop $ts: no row ends in two borders" "$WORK/c8_on.txt" <<PY
bad = [i + 1 for i, l in enumerate(lines) if l.rstrip().endswith("││")]
ok = not bad
detail = "rows %s end in two borders\n%s" % (bad, text)
PY
      # a smooth scroll to the row a tab runs into (line 1's at 80 columns,
      # line 8's at 50): the first shown row is the rest of that tab
      line=1
      [ "$cols" = 50 ] && line=8
      lua_cmd "vim.wo.smoothscroll = true vim.fn.winrestview({ topline = $line, topfill = 0, skipcol = 0, lnum = $line, col = 0 }) vim.cmd('normal! ' .. string.char(5)) vim.cmd('redraw!')"
      rb_capture "$WORK/c8_soff.txt" "$WORK/c8_son.txt"
      rb_compare "$cols columns, tabstop $ts, a smooth scroll into a tab" "$WORK/c8_soff.txt" "$WORK/c8_son.txt" "$cols" 2
      lua_cmd "vim.wo.smoothscroll = false vim.fn.winrestview({ topline = 1, topfill = 1, skipcol = 0, lnum = 1, col = 0 }) vim.cmd('redraw!')"
    done
    quit_nb
  done
}

# rb_cost_lua writes a script: what the right border's columns took during redraws of the whole screen
# (the median of nine, CPU time of the thread, and the verdict of tests/lib/cells/perfclock.lua against the 4 ms
# a redraw has) and one walk of the line by Neovim (the median CPU time), recorded as a line
# "cost N walk M skip S" and a line "pcv cpu STATE ..." in $WORK/rec.
rb_cost_lua() {
  { echo "local ROOT = [[$ROOT]]"; cat <<'LUA'
local R = require("jupynvim.notebook.render")
local PC = dofile(ROOT .. "/tests/lib/cells/perfclock.lua")
local f = R._rborder_cols
local meter = PC.meter()
R._rborder_cols = meter.wrap(f)
local skip = vim.fn.winsaveview().skipcol
local reds, walks = {}, {}
for _ = 1, 9 do
  meter.reset()
  vim.cmd("redraw!")
  reds[#reds + 1] = meter.take()
  walks[#walks + 1] = PC.run(function() vim.fn.virtcol2col(0, 2, skip + 1) end, 1).cpu
end
R._rborder_cols = f
table.sort(walks)
local cpu = {}
for i, s in ipairs(reds) do cpu[i] = s.cpu end
table.sort(cpu)
local v = PC.verdict(reds, 4 * PC.ms, 0.5, "cpu")
__rec(("cost %.3f walk %.3f skip %d"):format(cpu[5] / 1e6, walks[5] / 1e6, skip))
__rec("pcv cpu " .. v.state .. " " .. PC.report("p50", v, reds, 4 * PC.ms, "ms"))
-- under 2 ms more than the one walk of the line a view inside it needs (D24: an upper bound on a time, compared by hand)
local more_ok, more_note = PC.time_ok((cpu[5] - walks[5]) / 1e6 < PC.limit(2))
__rec(("costmore %s %.3f ms over the walk%s"):format(more_ok and "ok" or "over", (cpu[5] - walks[5]) / 1e6, more_note and ("  " .. more_note) or ""))
LUA
  } > "$WORK/rbcost.lua"
}

# A long line of text: every redraw decides the rows it shows, and the redraw
# budget (4 ms for the visible cells) holds for all of them. The cost is read
# inside a real redraw on a real screen. A pasted list, a JSON or base64 string
# on one line is this case: the busy ticker redraws twice a second while a cell
# runs.
case_9() {
  nbgen rblong "$WORK/rblong.ipynb"
  rb_cost_lua
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rblong.ipynb 80 60 "a = 1"
  render_quiet
  lua_cmd 'vim.api.nvim_win_set_cursor(0, { 2, 0 }) vim.cmd("redraw!")'
  lua_cmd "vim.cmd('luafile $WORK/rbcost.lua')"
  settle_cap "$WORK/c9_top.txt"
  lua_cmd 'vim.api.nvim_win_set_cursor(0, { 2, 99000 }) vim.cmd("redraw!")'
  lua_cmd "vim.cmd('luafile $WORK/rbcost.lua')"
  settle_cap "$WORK/c9_end.txt"
  grep '^cost ' "$WORK/rec"
  grep '^pcv \|^costmore ' "$WORK/rec"
  check_py "100,000 characters on a line, its start on screen: the right border's columns take under 4 ms of CPU of a redraw" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("cost ")]
v = [l.split() for l in lines if l.startswith("pcv ")]
ok = len(c) == 2 and len(v) == 2 and v[0][2] != "FAIL"
detail = "readings %r %r" % (c, v)
PY
  check_py "and with the cursor at its far end, the view scrolled inside the line: one walk of the line and under 2 ms more" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("cost ")]
m = [l.split() for l in lines if l.startswith("costmore ")]
ok = len(c) == 2 and len(m) == 2 and m[1][1] == "ok" and int(c[1][5]) > 0
detail = "readings %r %r" % (c, m)
PY
  local f
  for f in top end; do
    check_py "the long line's rows on screen ($f): the rows of numbers end in the border, none in two" "$WORK/c9_$f.txt" <<PY
rows = [l for l in lines if "1234," in l]
bad = [r for r in rows if len(r) < 80 or r[79] != "│" or r.rstrip().endswith("││")]
ok = len(rows) > 40 and not bad
detail = "%d rows of numbers, these wrong:\n%s" % (len(rows), "\n".join(bad[:6]))
PY
  done
  quit_nb
}

# A paragraph on one line: the walk reads a line 512 bytes at a time, and the
# word a row break looks ahead over can start in the next 512 while curly quotes
# and accents sit right before it. The rows of the comment and of the edit box,
# read against the screen with the right border off.
case_10() {
  nbgen rbpara "$WORK/rbpara.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbpara.ipynb 80 60 "dataset"
  render_quiet
  rb_capture "$WORK/c10_coff.txt" "$WORK/c10_con.txt"
  rb_compare "the comment in the code cell" "$WORK/c10_coff.txt" "$WORK/c10_con.txt" 80 20
  k Enter
  render_quiet
  settle_cap "$WORK/c10_edit.txt"
  check_py "the markdown cell's edit box is open, its source shown raw" "$WORK/c10_edit.txt" <<PY
ok = sum("Markdown" in l for l in lines) == 1 and sum("│" in l and "dataset" in l for l in lines) >= 3
detail = text
PY
  rb_capture "$WORK/c10_off.txt" "$WORK/c10_on.txt"
  rb_compare "the paragraph in the edit box" "$WORK/c10_off.txt" "$WORK/c10_on.txt" 80 20
  check_py "the paragraph in the edit box: no row ends in two borders" "$WORK/c10_on.txt" <<PY
bad = [i + 1 for i, l in enumerate(lines) if l.rstrip().endswith("││")]
ok = not bad
detail = "rows %s end in two borders\n%s" % (bad, text)
PY
  k Escape
  quit_nb
}

# rb_keys_lua writes a script: from then on, per key pressed in the mode given to __rbkeys_start, the time
# of both providers' callbacks whole (the border's on_start, on_win, on_line and on_end through the hook
# `_rborder_provider`, and the floats' module's through `BF._provider`, each registered again wrapped and
# put back by __rbkeys_stop), by CPU time of the thread and by wall time, summed per key by a perfclock.lua
# meter (the clock's own cost taken off), and the lines walked. __rbkeys_reset clears what the tries before
# have; __rbkeys_stop(specs) records "keys N p95 P median M walks W cpu_p95 C cpu_median D" (ms: P and M the
# wall figures, W the most lines walked for one key) and, for each spec { field, q, limit_ms }, a line
# "pcv FIELD STATE ..." with the verdict of tests/lib/cells/perfclock.lua over all the tries (STATE PASS, FAIL or
# UNDECIDED, which passes and says so), and "slices N p95 P max X" (ms) for the warm-up's slices between the
# keys. What a slice walks and takes is idle time: it is not counted in a key's walks and time.
# A work loop (__rbkeys_start(mode, true), D20): the collector collected and stopped while the keys are typed,
# the heap read at every key boundary; __rbkeys_stop(specs, id) restarts it and records "pcw instr STATE ..."
# and "pcw kb STATE ..." (PC.work over the keys: the mean of a key's instructions, in thousands, and of the
# garbage made inside the wrapped callbacks, in KB, against tests/lib/cells/budget_ki.lua) and "workgc shrinks
# N boundaries K stopped 1" (N: of the K key boundaries, typed keys and the commands' keys around them, those at
# which the heap was smaller than at the one before; with the collector stopped it never is). With JNV_PC_CAL set the readings go to $WORK/rec as "cal" lines instead (PC.cal_sink).
# __rbred_start and __rbred_stop do the same per redraw of the notebook's window: "redraws N ms T" (how many
# cycles drew it and the wall ms from the first one's start to the last one's end, counting only the cycles
# up to the one that left no line for the next), "rcv ..." the completion (D21: the redraws of each try, the
# redraw asked, the lines the completing redraw drew against the lines queued, the lines it walked, and the
# best try's time against 300 ms) and "rvv ..." verdict lines for the share of each.
rb_keys_lua() {
  { echo "local ROOT = [[$ROOT]]"; cat <<'LUA'
local R = require("jupynvim.notebook.render")
local BF = require("jupynvim.notebook.rborder_float")
local PC = dofile(ROOT .. "/tests/lib/cells/perfclock.lua")
-- JNV_RB_SLOW_WARM=MS (a proof, never in the suite): each line the warm-up walks takes MS more (counted where the
-- walk counts its lines, R._rborder_walks, only inside a warm step), a warm-up gone slow
if tonumber(vim.env.JNV_RB_SLOW_WARM) then
  local slow, inner, warming, walks = tonumber(vim.env.JNV_RB_SLOW_WARM) * 1e6, R._rborder_warm_step, false, nil
  walks, R._rborder_walks = R._rborder_walks, nil
  setmetatable(R, {
    __index = function(_, k) if k == "_rborder_walks" then return walks end end,
    __newindex = function(t, k, v)
      if k ~= "_rborder_walks" then return rawset(t, k, v) end
      if warming then
        local t0 = vim.uv.hrtime()
        while vim.uv.hrtime() - t0 < slow do end
      end
      walks = v
    end,
  })
  R._rborder_warm_step = function(...)
    warming = true
    local ok, more = pcall(inner, ...)
    warming = false
    if not ok then error(more) end
    return more
  end
end
local cols, ctx = R._rborder_cols, R._rborder_ctx
local warm_step = R._rborder_warm_step
local border_ns, border_p, float_ns, float_p = R._rborder_ns, R._rborder_provider, BF._ns, BF._provider
local meter = PC.meter()
-- the readings of the limits (JNV_PC_CAL) go to the record, which the loops copy to their output
PC.cal_sink = __rec
local all, tries_walks = {}, 0
local try, walks, ns = {}, {}, nil
local heap   -- in a work loop, the heap at every key boundary (KB), the collector stopped
local seen, warm_walks, slices = 0, 0, {}
local function wrapped(p)
  local w = {}
  for _, name in ipairs({ "on_start", "on_win", "on_line", "on_end" }) do
    if p[name] then w[name] = meter.wrap(p[name]) end
  end
  return w
end
local cycles_now, cycles = 0, {}   -- redraw cycles (the border's on_end) since the last key, and per key
local lines_now, lines_per = 0, {}   -- lines the border's on_line was given since the last key, and per key
-- every line Neovim draws, whatever draws it: a provider of its own that only counts (D16, B15: a typed key draws at
-- most the typed line's rows plus 2), and, per key, the text rows of the line the key was typed in
local rows_ns = vim.api.nvim_create_namespace("cbx.rows")
local rows_now, rows_per, text_per = 0, {}, {}
local function wrap_providers()
  local w = wrapped(border_p)
  local on_end, on_line = w.on_end, w.on_line
  w.on_end = function(...)
    cycles_now = cycles_now + 1
    return on_end(...)
  end
  w.on_line = function(...)
    lines_now = lines_now + 1
    return on_line(...)
  end
  vim.api.nvim_set_decoration_provider(border_ns, w)
  vim.api.nvim_set_decoration_provider(float_ns, wrapped(float_p))
end
local function restore_providers()
  vim.api.nvim_set_decoration_provider(border_ns, border_p)
  vim.api.nvim_set_decoration_provider(float_ns, float_p)
end
-- JNV_RBPROF=1 (a diagnostic, never in the suite): the time of the parts of the border's work per key as well,
-- each wrapped by a meter of its own (their clock costs are in the figures)
local parts = {}
if vim.env.JNV_RBPROF then
  for _, d in ipairs({ { "ctx", R, "_rborder_ctx" }, { "cols", R, "_rborder_cols" }, { "bf_begin", BF, "begin" }, { "bf_note", BF, "note" },
    { "bf_finish", BF, "finish" }, { "warm_note", R, "_rborder_warm_note" } }) do
    if d[2][d[3]] then
      local m = PC.meter()
      d[2][d[3]] = m.wrap(d[2][d[3]])
      parts[#parts + 1] = { d[1], m }
    end
  end
  -- what _rborder_ctx calls, while it runs
  local in_ctx = false
  local ctx_inner = R._rborder_ctx
  R._rborder_ctx = function(...)
    in_ctx = true
    local a = ctx_inner(...)
    in_ctx = false
    return a
  end
  for _, d in ipairs({ { "ctx.winsaveview", vim.fn, "winsaveview" }, { "ctx.getwininfo", vim.fn, "getwininfo" }, { "ctx.win_call", vim.api, "nvim_win_call" },
    { "ctx.get_option", vim.api, "nvim_get_option_value" }, { "ctx.getcellwidths", vim.fn, "getcellwidths" }, { "ctx.ranges", require("jupynvim.notebook.cellmode"), "ranges" } }) do
    local orig = d[2][d[3]]
    local m = PC.meter()
    local w = m.wrap(orig)
    d[2][d[3]] = function(...)
      if in_ctx then return w(...) end
      return orig(...)
    end
    parts[#parts + 1] = { d[1], m }
  end
end
function _G.__rbkeys_reset() all, tries_walks, slices = {}, 0, {} end
function _G.__rbkeys_start(mode, work)
  -- a warm-up pass still running is not a keystroke's work: wait for it to end
  vim.wait(10000, function() return not R._rborder_warming() end, 5)
  R._rborder_warm_step = function()
    local t0, w0 = vim.uv.hrtime(), R._rborder_walks
    local ok, more = pcall(warm_step)
    warm_walks = warm_walks + R._rborder_walks - w0
    slices[#slices + 1] = (vim.uv.hrtime() - t0) / 1e6
    if not ok then error(more) end
    return more
  end
  try, walks, warm_walks, seen = {}, {}, 0, R._rborder_walks
  cycles, lines_per, cycles_now, lines_now = {}, {}, 0, 0
  rows_now, rows_per, text_per = 0, {}, {}
  vim.api.nvim_set_decoration_provider(rows_ns, { on_line = function() rows_now = rows_now + 1 end })
  wrap_providers()
  heap = nil
  if work then
    -- a key's work is read with the collector stopped: its steps for garbage other code made would land in the
    -- callbacks (D20); collected first, so the loop starts from what is live
    collectgarbage("collect")
    collectgarbage("stop")
    heap = { collectgarbage("count") }
  end
  meter.reset()
  for _, p in ipairs(parts) do p[2].reset() end
  ns = vim.on_key(function()
    -- this key's work is done when the next one comes
    local s = meter.take()
    if heap then heap[#heap + 1] = collectgarbage("count") end
    if vim.api.nvim_get_mode().mode == mode then
      try[#try + 1] = s
      walks[#walks + 1] = R._rborder_walks - seen - warm_walks
      cycles[#cycles + 1], lines_per[#lines_per + 1] = cycles_now, lines_now
      rows_per[#rows_per + 1] = rows_now
      if vim.env.JNV_RBPROF then
        -- (a diagnostic) what each part took for this key, and the walks it made
        for _, p in ipairs(parts) do
          p[4] = p[4] or {}
          p[4][#p[4] + 1] = ("%.0f"):format((p[2].cpu - (p[3] or 0)) / 1e3)
        end
        local w = R._rborder_walks - seen - warm_walks
        parts.walks = parts.walks or {}
        parts.walks[#parts.walks + 1] = w
        parts.gc = parts.gc or {}
        parts.gc[#parts.gc + 1] = ("%.0f"):format(collectgarbage("count"))
      end
      -- the cursor is still in the line the last key typed in
      local row = vim.api.nvim_win_get_cursor(0)[1] - 1
      local okt, th = pcall(vim.api.nvim_win_text_height, 0, { start_row = row, end_row = row })
      text_per[#text_per + 1] = okt and math.max(th.all - (th.fill or 0), 1) or 1
    end
    if vim.env.JNV_RBPROF then for _, p in ipairs(parts) do p[3] = p[2].cpu end end
    seen, warm_walks, cycles_now, lines_now, rows_now = R._rborder_walks, 0, 0, 0, 0
  end)
end
-- __rbwarm: from line 1, the warm-up is let end and the lines the memo knows are counted
-- ("warm N", before any key); __rbcmp: each source line of the first cell as the memo gives
-- it against the same line walked a character at a time with nothing kept ("cmp rows N bad B")
function _G.__rbwarm()
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd("redraw!")
  vim.wait(10000, function() return not R._rborder_warming() end, 5)
  local n = 0
  for _ in pairs(R._rborder_ctx(vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf(), 0, 0).memo.cols) do n = n + 1 end
  __rec("warm " .. n)
end
-- __rbpace FLOOR: the time between two keys of a <C-f> run on this machine ("pace S MS F": seconds, the ms of the
-- control below here and the run's machine factor). A person pages at FLOOR (0.15 s) on the machine the case was set on, an M3 Max, where the
-- warm-up walks the page after the next key well before it comes. A slower machine (the CI's runners read 3.6 and
-- 7.5 times its CPU time for a key) gives the warm-up as many times the work for a page in the same time, so the
-- keys come as many times further apart: how much slower this machine is is read from a control of the walk's kind
-- that is not the walk (a Thai text taken a character at a time, each one's width asked of Neovim, the best of
-- seven runs) against RB_CONTROL_MS, its time on that Mac in this case's sessions (the highest of twenty-four
-- readings there, 0.50 to 0.63), never faster than FLOOR and at most eight times it (the Rust budgets' rule:
-- core/native/tests/image_perf.rs). The walk itself sets nothing here, so a warm-up that walks slower than it did, or
-- less in its slices, falls behind the keys and fails, on every machine (each line 5 ms slower: th at 380x100 walks
-- at its keys, where a pace taken from the walk stretched to 1.7 s and passed).
-- The control reads the CPU at its best, and a machine is slower than that in two ways it does not see: its timers
-- come late (a clamped process's: the warm-up's slices are 2 ms apart and start 20 ms after a redraw, render.lua
-- RB_WARM_GAP and RB_WARM_WAIT, and on the macOS runner a 5 ms sleep takes 20) and its CPUs are busy (3 vCPUs for 3
-- sections at once). There the control read 0.655 ms, this Mac's speed, while a key took 6 times its CPU time here,
-- and th at 380x100 walked 92 lines at keys 0.156 s apart. So the keys are also held at the run's machine factor (the
-- larger of the CPU and the timers against this Mac, tests/lib/suite/machine_factor.lua, read by no walk): 1.00 on
-- this Mac, 4.25 on that runner.
local RB_CONTROL_MS = 0.63
local RB_CONTROL_TEXT = string.rep("การฝึกอบรมโมเดลใช้เวลานาน เราบันทึกค่าความสูญเสีย ", 6)
function _G.__rbpace(floor)
  local best = math.huge
  for _ = 1, 7 do
    local t0, w = vim.uv.hrtime(), 0
    for _ = 1, 10 do
      for ch in RB_CONTROL_TEXT:gmatch("[%z\1-\127\194-\244][\128-\191]*") do w = w + vim.fn.strdisplaywidth(ch) end
    end
    best = math.min(best, (vim.uv.hrtime() - t0) / 1e6)
  end
  local pace = floor * math.min(8, math.max(1, best / RB_CONTROL_MS, PC.factor()))
  __rec(("pace %.3f %.3f %.2f"):format(pace, best, PC.factor()))
end
function _G.__rbcmp()
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local last = vim.api.nvim_buf_line_count(buf) - 1
  local r = require("jupynvim.notebook.cellmode").ranges(buf)[1]
  local ctx = R._rborder_ctx(win, buf, 0, last)
  ctx.skip = 0
  local ex = R._rborder_ctx(win, buf, 0, last)
  ex.skip, ex.exact = 0, true
  ex.memo = { cols = {}, cells = {}, widths = {}, steps = {}, heads = {} }
  local bad, rows = 0, 0
  for row = r.start, r.stop - 1 do
    rows = rows + 1
    if not vim.deep_equal(cols(win, buf, row, ctx), cols(win, buf, row, ex)) then bad = bad + 1 end
  end
  __rec(("cmp rows %d bad %d"):format(rows, bad))
end
-- __rbmarks: a mark on every `every`th line from the view's top on, 40 lines past each end of
-- it, as a type checker's hints or diagnostics would have them, and a redraw that sees them
function _G.__rbmarks(every, pos, whole)
  local buf = vim.api.nvim_get_current_buf()
  local mns = vim.api.nvim_create_namespace("cbx_rbmarks")
  local top, bot = vim.fn.line("w0") - 1, vim.fn.line("w$") - 1
  if whole then top, bot = 40, vim.api.nvim_buf_line_count(buf) - 41 end
  for row = math.max(top - 40, 0), bot + 40 do
    local t = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
    if (row - top) % every == 0 and t and #t > 4 then
      if pos == "inline" then
        vim.api.nvim_buf_set_extmark(buf, mns, row, 4, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
        if whole then vim.api.nvim_buf_set_extmark(buf, mns, row, math.floor(#t / 2), { virt_text = { { " -> None", "Comment" } }, virt_text_pos = "inline" }) end
      else
        vim.api.nvim_buf_set_extmark(buf, mns, row, 0, { virt_text = { { "    ", "" }, { "E Cannot access attribute", "Comment" } }, virt_text_pos = "eol" })
      end
    end
  end
  vim.cmd("redraw!")
end
local function quantile(sorted, q) return sorted[math.max(1, math.min(#sorted, math.ceil(q * #sorted)))] end
-- the verdicts of the specs over every try so far
local function judge(specs, prefix)
  for _, sp in ipairs(specs or {}) do
    local v = PC.verdict(all, sp[3] * PC.ms, sp[2], sp[1])
    __rec(("%s %s %s %s"):format(prefix, sp[1], v.state, PC.report(("p%d"):format(sp[2] * 100), v, all, sp[3] * PC.ms, "ms")))
  end
end
function _G.__rbkeys_stop(specs, id)
  vim.on_key(nil, ns)
  -- a work loop: the collector runs again, and the next loop starts from a collected heap
  local wheap = heap
  heap = nil
  if wheap then
    collectgarbage("restart")
    collectgarbage("collect")
  end
  restore_providers()
  vim.api.nvim_set_decoration_provider(rows_ns, {})
  R._rborder_warm_step = warm_step
  table.remove(try, 1) -- before the first key: nothing of it
  table.remove(walks, 1)
  table.remove(rows_per, 1)
  table.remove(text_per, 1)
  do
    -- the lines drawn after a key: the most of any key, the median, and the most text rows a typed line had
    local most, tmost, sorted = 0, 1, {}
    for i, r in ipairs(rows_per) do
      most, tmost, sorted[i] = math.max(most, r), math.max(tmost, text_per[i]), r
    end
    table.sort(sorted)
    __rec(("rows max %d median %d text %d keys %d list %s"):format(most, sorted[math.ceil(#sorted / 2)] or 0, tmost, #sorted,
      table.concat(rows_per, ",")))
  end
  if vim.env.JNV_RBPROF then
    -- (a diagnostic) the CPU time of every key of this try in us, in the order typed
    local l = {}
    for i, s in ipairs(try) do l[i] = ("%.0f"):format(s.cpu / 1e3) end
    __rec("klist " .. table.concat(l, ","))
    for _, p in ipairs(parts) do __rec("kpart " .. p[1] .. " " .. table.concat(p[4] or {}, ",")) p[4] = nil end
    __rec("kwalks " .. table.concat(parts.walks or {}, ","))
    __rec("kgc " .. table.concat(parts.gc or {}, ","))
    parts.walks, parts.gc = nil, nil
  end
  if id then
    -- the work of a key (D20): its instructions and the border's own garbage, the mean of the keys of this loop
    local vi = PC.work(id, try, "mean")
    __rec(("pcw instr %s %s"):format(vi.state, PC.work_report(vi, try, "mean")))
    local vk = PC.work(id .. " kb", try, "mean", "kb")
    __rec(("pcw kb %s %s"):format(vk.state, PC.work_report(vk, try, "mean")))
    local shrinks = 0
    for i = 1, #(wheap or {}) - 1 do
      if wheap[i + 1] < wheap[i] then shrinks = shrinks + 1 end
    end
    __rec(("workgc shrinks %d boundaries %d stopped %d"):format(shrinks, math.max(#(wheap or {}) - 1, 0), wheap and 1 or 0))
  end
  for _, s in ipairs(try) do all[#all + 1] = s end
  local most = 0
  for _, w in ipairs(walks) do most = math.max(most, w) end
  tries_walks = math.max(tries_walks, most)
  local wall, cpu = {}, {}
  for i, s in ipairs(all) do wall[i], cpu[i] = s.wall / 1e6, s.cpu / 1e6 end
  table.sort(wall)
  table.sort(cpu)
  __rec(("keys %d p95 %.3f median %.3f walks %d cpu_p95 %.3f cpu_median %.3f"):format(#all, quantile(wall, 0.95), quantile(wall, 0.5),
    tries_walks, quantile(cpu, 0.95), quantile(cpu, 0.5)))
  local cs, ls = 0, 0
  for _, c in ipairs(cycles) do cs = cs + c end
  for _, c in ipairs(lines_per) do ls = ls + c end
  for _, p in ipairs(parts) do __rec(("part %s us_per_key %.1f calls_per_key %.1f"):format(p[1], p[2].cpu / math.max(#cycles, 1) / 1e3, p[2].calls / math.max(#cycles, 1))) end
  __rec(("shape cycles_per_key %.2f lines_per_key %.1f"):format(cs / math.max(#cycles, 1), ls / math.max(#lines_per, 1)))
  judge(specs, "pcv")
  table.sort(slices)
  if #slices > 0 then
    __rec(("slices %d p95 %.3f max %.3f"):format(#slices, slices[math.ceil(#slices * 0.95)], slices[#slices]))
  end
end
-- per redraw of the current window: a cycle that runs the border's on_win for it ends at the border's on_end.
-- __rbred_start wraps the providers, __rbred_try starts one cold try (the memo forgotten unless asked not to, the
-- page drawn: what follows is the event loop's), __rbred_stop ends: the verdicts of the specs over the share of
-- every redraw, and for each try how many redraws it took to leave no line for another and in how many ms.
-- rpend[t]: the redraws the border had asked for (R._rborder_pending_redraws) when try t started, so the asks of a try
-- are counted to the start of the next one (an ask's redraw can run inside the ask itself, before a second ask)
local rcycles, rwin, rstart, rcpu0, rtries, rpend
function _G.__rbred_start()
  rwin = vim.api.nvim_get_current_win()
  rcycles, rstart, rtries, rpend = {}, nil, {}, {}
  all = {}
  local w = wrapped(border_p)
  local on_start, on_win, on_line, on_end = w.on_start, w.on_win, w.on_line, w.on_end
  local mine = false
  -- per cycle (D21): the lines it drew in the window and the border's walks from its start
  local rlines, rwalks0 = 0, 0
  w.on_start = function(...)
    rcpu0 = PC.cpu()
    rstart = vim.uv.hrtime()
    mine = false
    rlines, rwalks0 = 0, R._rborder_walks
    if on_start then return on_start(...) end
  end
  w.on_win = function(_, win, ...)
    if win == rwin then mine = true end
    return on_win(_, win, ...)
  end
  w.on_line = function(_, win, ...)
    if win == rwin then rlines = rlines + 1 end
    return on_line(_, win, ...)
  end
  w.on_end = function(...)
    local a = on_end(...)
    local s = meter.take()
    if mine then
      -- the cycle's own CPU time and wall time, from its on_start to here (D14b: PC.cycles_clean)
      local t1 = vim.uv.hrtime()
      local c1 = PC.cpu()
      -- and what it left queued for the window, in lines (D21)
      local q = R._rborder_queued()[rwin]
      rcycles[#rcycles + 1] = { s = s, t0 = rstart, t1 = t1, c1 = c1, cpu = c1 - rcpu0, wall = t1 - rstart, left = R._rborder_completing(),
        slices = R._rborder_completion_slices, pend = R._rborder_pending_redraws,
        lines = rlines, walks = R._rborder_walks - rwalks0, queued = q and (q.hi - q.lo + 1) or 0 }
      all[#all + 1] = s
    end
    return a
  end
  vim.api.nvim_set_decoration_provider(border_ns, w)
  vim.api.nvim_set_decoration_provider(float_ns, wrapped(float_p))
  meter.reset()
end
function _G.__rbred_mark()
  rtries[#rtries + 1] = #rcycles + 1
  rpend[#rtries] = R._rborder_pending_redraws
end
-- (a key typed in the last 50 ms gives a redraw the smaller walk budget: the command that asks for this try is
-- typed, so the draw comes 200 ms after its last key, as a redraw does that no key asked for)
function _G.__rbred_try(keep)
  vim.defer_fn(function()
    rtries[#rtries + 1] = #rcycles + 1
    rpend[#rtries] = R._rborder_pending_redraws
    if not keep then R._rborder_forget() end
    vim.cmd("redraw!")
  end, 200)
end
function _G.__rbred_stop(specs)
  restore_providers()
  local tries = {}
  for t, from in ipairs(rtries) do
    local to = (rtries[t + 1] or #rcycles + 1) - 1
    local n, first, last, last_c, last_i = 0, rcycles[from] and rcycles[from].t0, nil, nil, from
    local cpu, wall, off = 0, 0, 0
    local cyc = {}
    for i = from, to do
      local c = rcycles[i]
      n = n + 1
      last, last_c, last_i = c.t1, c.c1, i
      cpu, wall, off = cpu + c.s.cpu, wall + c.s.wall, off + (c.s.offcore or 0)
      cyc[#cyc + 1] = { cpu = c.cpu, wall = c.wall }
      if not c.left then break end
    end
    if first then
      -- from the end of the first redraw: what the border still takes after it (a redraw of a big window is Neovim's
      -- own tens of ms), which is how long rows wait for a border
      local ms = (last - rcycles[from].t1) / 1e6
      -- clean: the shares of its redraws ran undisturbed (little time on efficiency cores, the callbacks' wall time
      -- and CPU time alike), so that the redraws taken were the work's own; and so did the redraw cycles whole, from
      -- on_start to on_end (D14b: most of that is Neovim's own redraw, which the callbacks' time does not show)
      local cb_clean = (PC.offcore() == nil or off <= 0.05 * cpu + 20e3) and (wall - cpu) <= 0.05 * wall + 0.2e6
      local cy_clean = PC.cycles_clean(cyc)
      -- what the border controls (D21): the redraws (n), the redraws it asked for to the next try's start (one: the completion), the lines the
      -- completing redraw drew against the most the cycles before it left queued (+ 1: the line shown whole before a range
      -- that is the line shown in part), the lines it walked (none: every line a memo hit), and a try that ended complete
      local fc, lc = rcycles[from], rcycles[last_i]
      local q = 0
      for i = from, last_i - 1 do q = math.max(q, rcycles[i].queued) end
      local t_ = { n, ms, cb_clean and cy_clean, asked = (rpend[t + 1] or R._rborder_pending_redraws) - fc.pend, q = q,
        d = n > 1 and lc.lines or 0, w = n > 1 and lc.walks or 0, incomplete = lc.left }
      t_.bad = n > 3 or t_.asked > 1 or t_.d > t_.q + 1 or t_.w > 0 or t_.incomplete
      tries[#tries + 1] = t_
      __rec(("redraws %d ms %.3f try %d clean %d cycles %d"):format(n, ms, t, cb_clean and 1 or 0, cy_clean and 1 or 0))
      -- the thread's CPU time over the same span (which no verdict reads): how much of the try's time is work and how
      -- much the waits between its redraws and slices; the last redraw's own CPU time and the border's share of it, the
      -- completion's slices and the redraws it asked for in the span
      local lc = rcycles[last_i]
      __rec(("tryspan %d wall %.3f cpu %.3f last %.3f border %.3f slices %d asked %d"):format(t, ms, (last_c - rcycles[from].c1) / 1e6,
        n > 1 and lc.cpu / 1e6 or 0, n > 1 and lc.s.cpu / 1e6 or 0, lc.slices - rcycles[from].slices, lc.pend - rcycles[from].pend))
    end
  end
  -- the completion (D21): every try within 3 redraws, one of them asked, drawing at most the lines left and one more, walking
  -- none, complete; and the best try with a completion within 300 ms of the end of its first redraw, a liveness bound
  -- (PC.tries: a clean try beyond it fails; a try the first redraw completed has no completion to time). The counts printed
  -- are the first bad try's, else the last one's.
  local vals, bad = {}, nil
  for _, t in ipairs(tries) do
    if t[1] > 1 then vals[#vals + 1] = { t[2], t[3] } end
    if t.bad and not bad then bad = t end
  end
  local v = #vals > 0 and PC.tries(vals, 300) or { state = "PASS", value = 0, basis = "none" }
  local c = bad or tries[#tries]
  local state = (bad or v.state == "FAIL") and "FAIL" or v.state
  __rec(("rcv %s completion: best %s ms in %d tries (%s), redraws %d asked %d drawn %d of %d walks %d%s"):format(state,
    v.value == math.huge and "over" or ("%.3f"):format(v.value), #tries, v.basis, c and c[1] or 0, c and c.asked or 0, c and c.d or 0,
    c and c.q or 0, c and c.w or 0, (c and c.incomplete) and ", incomplete" or ""))
  judge(specs, "rvv")
end
LUA
  } > "$WORK/rbkeys.lua"
}

# rb_verdicts TAG FILE: the verdicts of a run (the "pcv" lines of $WORK/rec, the last of each field and
# quantile): none FAIL; UNDECIDED passes and shows. KINDS names what they hold, for the check's name.
rb_verdicts() {
  local tag="$1" kinds="$2" prefix="${3:-pcv}"
  grep "^$prefix " "$WORK/rec" | awk '{ k = $2 " " $4; last[k] = $0 } END { for (k in last) print last[k] }' | sed "s/^/  $tag: /"
  check_py "$tag: $kinds" "$WORK/rec" <<PY
c = [l.split(None, 3) for l in lines if l.startswith("$prefix ")]
last = {}
for r in c:
    # "pcv FIELD STATE pQ: ..." : the last verdict of each field and quantile
    key = (r[1], r[3].split(":")[0] if len(r) > 3 else "")
    last[key] = r
ok = len(last) >= 1 and all(r[2] != "FAIL" for r in last.values())
detail = "\n".join(" ".join(r) for r in last.values()) or "no verdict recorded"
PY
}

# rb_work TAG: the work of a key, read by the work loop of rb_type_loop (D20, B12, B13): the "pcw" lines of its
# instructions and of the border's own garbage, neither FAIL (NOCOUNTER, on a host with no instruction counter, and
# CAL, while the limits are read, pass, CAL with each reading's "cal" line in the record), and the heap never smaller
# at a key boundary than at the one before (the collector stayed stopped through the loop).
rb_work() {
  local tag="$1"
  grep '^pcw \|^workgc ' "$WORK/rec" | tail -3 | sed "s/^/  $tag: /"
  check_py "$tag: the work of a key is within its limit (instructions and the border's own garbage, mean of 30 keys, collector stopped)" "$WORK/rec" <<PY
w = [l.split(None, 3) for l in lines if l.startswith("pcw ")]
g = [l.split() for l in lines if l.startswith("workgc ")]
# pcw FIELD STATE REPORT; workgc shrinks N boundaries K stopped S (K: the keys of the loop and of the commands around it)
fields = sorted(r[1] for r in w)
# while the limits are read (CAL) each reading is a "cal" line of the record (PC.cal_sink), which the loop copies out
need = {"key $tag" + (" kb" if r[1] == "kb" else "") for r in w if r[2] == "CAL" and (": %s none " % r[1]) not in r[3]}
have = {c[1] for c in (l.split("\t") for l in lines if l.startswith("cal\t")) if len(c) == 4}
ok = fields == ["instr", "kb"] and all(r[2] in ("PASS", "NOCOUNTER", "CAL") and not (r[1] == "kb" and r[2] == "NOCOUNTER") for r in w) \
    and len(g) == 1 and g[0][1:3] == ["shrinks", "0"] and int(g[0][4]) >= 25 and g[0][5:7] == ["stopped", "1"] and need <= have
detail = "\n".join(" ".join(r) for r in w + g) or "no work line recorded"
PY
}

# rb_retry_wanted N [FILE]: whether a time loop takes another try: one of the last N verdicts ("pcv" lines of $WORK/rec, or
# of FILE) is undecided because its samples were disturbed (UNDECIDED busy), which more samples can decide. A verdict
# undecided by the load (UNDECIDED load, D24: the same figure however many samples) ends the loop like one that is decided.
rb_retry_wanted() {
  grep '^pcv ' "${2:-$WORK/rec}" | tail -"$1" | grep -q 'UNDECIDED busy'
}

# rb_retry_check: the loops' pattern against the lines perfclock.lua prints for each basis of a verdict (made samples: disturbed
# ones, clean ones over the limit at a load of 99 and of 1, ones within it): only the disturbed ones call for another try
rb_retry_check() {
  cat > "$WORK/retry_lines.lua" <<LUA
local PC = dofile("$ROOT/tests/lib/cells/perfclock.lua")
-- (the limits as written: made-up samples read the same whatever the machine factor of the run)
PC._factor = 1
local ms = 1e6
local function made(cpu, clean)
  local t = {}
  for i = 1, 20 do t[i] = { cpu = cpu, wall = cpu, clean = clean } end
  return t
end
local function put(name, load, cpu, clean)
  PC._load = function() return load end
  local samples = made(cpu * ms, clean)
  local v = PC.verdict(samples, 1.5 * ms, 0.5, "cpu")
  local f = assert(io.open("$WORK/retry_" .. name .. ".txt", "w"))
  f:write("pcv cpu " .. v.state .. " " .. PC.report("p50", v, samples, 1.5 * ms, "ms") .. "\n")
  f:close()
end
put("busy", 1, 9, false)
put("load", 99, 9, true)
put("fail", 1, 9, true)
put("pass", 99, 1, true)
LUA
  nvim --headless -u NONE -l "$WORK/retry_lines.lua" > "$WORK/retry_lines.out" 2>&1
  local got="" k
  for k in busy load fail pass; do
    if rb_retry_wanted 1 "$WORK/retry_$k.txt"; then got="$got $k"; fi
  done
  printf 'retry:%s\n' "$got" > "$WORK/retry_got.txt"
  cat "$WORK/retry_lines.out" >> "$WORK/retry_got.txt"
  check_py "a time loop takes another try only for a verdict undecided by disturbed samples, not for one undecided by the load, a pass or a fail" "$WORK/retry_got.txt" <<PY
ok = lines[0] == "retry: busy"
detail = text
PY
}

# rb_key_time TAG [WHAT]: the time loop's verdicts (B12, the proposal's 1 ms): both providers' share of a keystroke, p95
# of CPU time and of wall time, each under 1 ms (perfclock.lua: UNDECIDED busy passes and shows)
rb_key_time() {
  local tag="$1" what="${2:-}"
  grep '^pcv ' "$WORK/rec" | awk '{ k = $2 " " $4; last[k] = $0 } END { for (k in last) print last[k] }' | sed "s/^/  $tag: /"
  check_py "$tag: both providers take under 1 ms of a keystroke (p95, CPU time and wall time)$what" "$WORK/rec" <<PY
c = [l.split(None, 3) for l in lines if l.startswith("pcv ")]
last = {}
for r in c:
    last[(r[1], r[3].split(":")[0] if len(r) > 3 else "")] = r
ok = sorted(last) == [("cpu", "p95"), ("wall", "p95")] and all(r[2] != "FAIL" and ("limit 1.000 ms" in r[3] or "(1.000 x" in r[3]) for r in last.values())
detail = "\n".join(" ".join(r) for r in last.values()) or "no verdict recorded"
PY
}

# rb_type_loop TAG: thirty keys typed into the cell's edit box (at the cursor, which the caller placed). First the work
# loop (D20): the collector stopped, the work of each key read ("pcw" lines, id "key TAG", the mean of the 30 keys;
# rb_work checks them); then the time loop, the collector running: up to three tries, the verdicts of both providers'
# time per key over all of them, p95 of CPU time and of wall time against the proposal's 1 ms (rb_key_time).
rb_type_loop() {
  local tag="$1" try i
  lua_cmd '__rbkeys_reset()'
  lua_cmd '__rbkeys_start("i", true)'
  tmux send-keys -t "=$S:" i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    tmux send-keys -t "=$S:" -l x
    sleep 0.12
  done
  tmux send-keys -t "=$S:" Escape
  nv_sync
  lua_cmd "__rbkeys_stop({}, [[key $tag]])"
  [ -n "${JNV_PC_CAL:-}" ] && grep "^cal	" "$WORK/rec" | sed "s/^/  $tag: /"
  lua_cmd '__rbkeys_reset()'
  for try in 1 2 3; do
    lua_cmd '__rbkeys_start("i")'
    tmux send-keys -t "=$S:" i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
      tmux send-keys -t "=$S:" -l x
      sleep 0.12
    done
    tmux send-keys -t "=$S:" Escape
    nv_sync
    lua_cmd "__rbkeys_stop({{'cpu',0.95,1},{'wall',0.95,1}})"
    rb_retry_wanted 2 || break
  done
  grep '^keys \|^shape \|^part \|^klist \|^kpart \|^kwalks \|^kgc ' "$WORK/rec" | tail -$((9 + ${JNV_RBPROF:+22} + 0)) | sed "s/^/  $tag: /"
}

# rb_type_page KIND COLS ROWS [EVERY POS]: the right border per keystroke, typing into a line
# of a page of wrapped lines, with a mark of POS (inline or eol) on every EVERYth line.
# Both providers whole, per key: the work (B12, D20: the instructions and the border's own garbage, mean of 30 keys with
# the collector stopped, against tests/lib/cells/budget_ki.lua), and the time, p95 of CPU time and of wall time under the
# proposal's 1 ms, judged by tests/lib/cells/perfclock.lua over up to three tries (a loaded machine stretches a reading:
# the clean ones decide). A typed key brings one redraw cycle (B17, D19): the shape line's mean of cycles per key is at
# most 1.3.
rb_type_page() {
  local kind="$1" cols="$2" rows="$3" every="${4:-}" pos="${5:-}" try i
  local tag="$kind at ${cols}x${rows}${every:+ with $pos marks on every ${every}nd line}"
  nbgen "rbpage:$kind:$cols" "$WORK/rbtype.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbtype.ipynb "$cols" "$rows" "#1 "
  render_quiet
  k Enter
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/rbkeys.lua')"
  lua_cmd 'vim.api.nvim_win_set_cursor(0, { 3, 2 })'
  [ -n "$every" ] && lua_cmd "__rbmarks($every, '$pos')"
  rb_type_loop "$tag"
  check_py "$tag: a keystroke walks at most the one line it changed" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("keys ")]
ok = len(c) >= 1 and all(int(r[1]) >= 25 and int(r[7]) <= 1 for r in c)
detail = "readings %r" % c
PY
  check_py "$tag: a typed key draws at most the typed line's rows plus 2 (B15)" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("rows ")]
# rows max M median D text T keys N
ok = len(c) >= 1 and all(int(r[8]) >= 25 and int(r[2]) <= int(r[6]) + 2 for r in c)
detail = "lines drawn per key (max, median), text rows of the typed line, keys: %r" % c
PY
  check_py "$tag: a typed key brings one redraw cycle (D19, B17)" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("shape ")]
# shape cycles_per_key C lines_per_key L
ok = len(c) >= 1 and all(float(r[2]) <= 1.3 for r in c)
detail = "redraw cycles per key, per try: %r" % [r[2] for r in c]
PY
  rb_work "$tag"
  rb_key_time "$tag"
  k Escape
  quit_nb
}

# Typing repaints the page, one line changed. What a line came to is kept, so
# the rest of the page costs no walk.
case_11() {
  rb_retry_check
  rb_keys_lua
  rb_type_page ascii 80 60
  rb_type_page ascii 200 55
  rb_type_page cjk 200 55
}

# rb_scroll_page KIND COLS ROWS LIMIT [hints]: the right border per half page scroll,
# through lines it has not seen, under LIMIT ms (the median of both providers' CPU time and wall time: the
# 4 ms is a budget for a redraw, and a loaded machine stretches single ones; the clean readings decide,
# tests/lib/cells/perfclock.lua). Neovim's own redraw of such a page is 0.8 to 1.9 ms of it. Up to three tries.
# With hints, two on every line of the cell.
rb_scroll_page() {
  local kind="$1" cols="$2" rows="$3" limit="$4" hints="${5:-}" try i
  nbgen "rbpage:$kind:$cols" "$WORK/rbtype.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbtype.ipynb "$cols" "$rows" "#1 "
  render_quiet
  k Enter
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/rbkeys.lua')"
  # the cold path: nothing walks a line before it is drawn, and nothing is kept from the try before: every page is new text
  lua_cmd 'require("jupynvim.notebook.render")._rborder_warm_on = false'
  lua_cmd 'local R = require("jupynvim.notebook.render") local c = R._rborder_ctx R._rborder_ctx = function(...) local x = c(...) x.memo = vim.tbl_extend("force", x.memo, { cols = {} }) return x end'
  lua_cmd "vim.cmd('luafile $WORK/rbkeys.lua')"
  [ -n "$hints" ] && lua_cmd '__rbmarks(1, "inline", true)'
  lua_cmd '__rbkeys_reset()'
  for try in 1 2 3; do
    lua_cmd 'vim.api.nvim_win_set_cursor(0, { 1, 0 }) vim.cmd("redraw!") __rbkeys_start("n")'
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      tmux send-keys -t "=$S:" C-d
      sleep 0.15
    done
    nv_sync
    lua_cmd "__rbkeys_stop({{'cpu',0.5,$limit},{'wall',0.5,$limit}})"
    rb_retry_wanted 2 || break
  done
  grep '^keys ' "$WORK/rec" | tail -1 | sed "s/^/  $kind ${cols}x${rows}: /"
  check_py "$kind at ${cols}x${rows}: every key scrolled to new text" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("keys ")]
ok = len(c) >= 1 and all(int(r[1]) >= 10 and int(r[7]) >= 5 for r in c)
detail = "readings %r" % c
PY
  rb_verdicts "$kind at ${cols}x${rows}" "a half page takes both providers under $limit ms (median of CPU time and of wall time)"
  rb_capture "$WORK/c12_off.txt" "$WORK/c12_on.txt"
  rb_compare "$kind at ${cols}x${rows}, scrolled" "$WORK/c12_off.txt" "$WORK/c12_on.txt" "$cols" 20
  k Escape
  quit_nb
}

# A half page scroll brings a page of new text: the walk takes a row at a time,
# so the cost goes with the rows of a page and not with its cells.
case_12() {
  rb_keys_lua
  rb_scroll_page ascii 240 70 2
  rb_scroll_page cjk 240 70 2.5
  rb_scroll_page ascii 380 100 2.5
  rb_scroll_page cjk 380 100 3.5
}

# rb_cf_page KIND COLS ROWS [md]: <C-f> through a notebook the warm-up has
# walked. The page of text is the one a half page scroll of case 12 would find
# new; here the pass has seen it, so a key walks no line and the border takes a
# table lookup. The best of three, as in rb_type_page. A slice of the warm-up that
# runs between two keys (a page past what the first pass reached) is idle time: not
# part of a key's walks and time (see rb_keys_lua). The keys come 0.15 s apart, or
# further apart on a slower machine by as much as a control that is not the walk reads
# slower than on an M3 Max, or the run's machine factor when that is more (__rbpace: the
# CI's runners take 3.6 (ubuntu) and 7.5 (macOS) times its CPU time for a key, and at
# 0.15 s the warm-up falls behind the keys there). Then what the memo holds is read
# against the exact walk, and the rows against the screen without the border.
rb_cf_page() {
  local kind="$1" cols="$2" rows="$3" md="${4:-}" try i name mode="rbpage:$1:$2"
  name="$kind at ${cols}x${rows}"
  local mark="#1 "     # a code cell's header; a markdown cell's lines are the page (a word every line has)
  if [ -n "$md" ]; then
    mode="$mode:md"
    name="$name in a markdown cell's edit box"
    mark="การฝึกอบรม"
  fi
  nbgen "$mode" "$WORK/rbtype.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  # Thai and Hindi: the mark is read off nvim's own screen (see open_nb)
  local how=""
  case "$kind" in th|hi) how=grid ;; esac
  open_nb rbtype.ipynb "$cols" "$rows" "$mark" "$how"
  render_quiet
  k Enter
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/rbkeys.lua')"
  # before any key: the pass has walked the page, so the memo knows far more than the first screen shows
  lua_cmd '__rbwarm()'
  grep '^warm ' "$WORK/rec" | sed "s/^/  $name: /"
  check_py "$name: the warm-up walked the page before the first key (the memo knows at least 150 lines)" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("warm ")]
ok = len(c) == 1 and int(c[0][1]) >= 150
detail = "readings %r" % c
PY
  # the keys come at a person's pace, held at this machine's speed by a control that is not the walk (__rbpace)
  local pace
  lua_cmd '__rbpace(0.15)'
  grep '^pace ' "$WORK/rec" | sed "s/^/  $name: /"
  pace="$(awk '$1 == "pace" { p = $2 } END { print p }' "$WORK/rec")"
  case "$pace" in
    ''|*[!0-9.]*) fail_later "$name: the pace of the keys was not measured (__rbpace gave '$pace')"; pace=0.15 ;;
  esac
  lua_cmd '__rbkeys_reset()'
  for try in 1 2 3; do
    lua_cmd 'vim.api.nvim_win_set_cursor(0, { 1, 0 }) vim.cmd("redraw!") __rbkeys_start("n")'
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      tmux send-keys -t "=$S:" C-f
      sleep "$pace"
    done
    nv_sync
    lua_cmd "__rbkeys_stop({{'cpu',0.5,1},{'cpu',0.95,4},{'wall',0.5,1},{'wall',0.95,4}})"
    rb_retry_wanted 4 || break
  done
  grep '^keys \|^slices ' "$WORK/rec" | tail -2 | sed "s/^/  $name: /"
  check_py "$name: every <C-f> after the warm-up walks no line" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("keys ")]
ok = len(c) >= 1 and all(int(r[1]) >= 10 for r in c) and min(int(r[7]) for r in c) == 0
detail = "readings %r" % c
PY
  rb_verdicts "$name" "both providers take under 1 ms of a key (median) and under 4 ms (p95), CPU time and wall time"
  # what the memo holds is what Neovim's own columns give: every line of the page
  lua_cmd '__rbcmp()'
  check_py "$name: every line of the page has the marks the character at a time walk gives" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("cmp ")]
ok = len(c) == 1 and int(c[0][2]) >= 400 and int(c[0][4]) == 0
detail = "readings %r" % c
PY
  # and on the screen, read as in case 12 where tmux and Neovim count the same cells: not Thai and
  # Hindi, where tmux gives a vowel sign that Neovim joins to its base (SARA AM, a conjunct) a cell of
  # its own, so every row of those is drawn off by a cell on this screen with or without the border
  if [ "$kind" = ar ] || [ "$kind" = tsvcjk ]; then
    rb_capture "$WORK/c14_off.txt" "$WORK/c14_on.txt"
    rb_compare "$name" "$WORK/c14_off.txt" "$WORK/c14_on.txt" "$cols" 20
  fi
  k Escape
  quit_nb
}

# <C-f> brings a page of text, and the warm-up has walked it all in idle time
# since the notebook opened: a table lookup a line, however wide the window and
# whatever the script (Thai and Hindi have marks that take no cell, Arabic runs
# right to left, tab separated Chinese pads each field to a tab stop).
case_14() {
  rb_keys_lua
  rb_cf_page th 380 100
  rb_cf_page hi 380 100
  rb_cf_page ar 380 100
  rb_cf_page tsvcjk 380 100
  rb_cf_page tsvcjk 240 70
  rb_cf_page th 380 100 md
}

# A blank is no text, in inline text as anywhere; a double-width character that
# starts in the last cell leaves a filler there. A blank that carries a mark is
# text: the row keeps it.
rb_mark_rows() {
  local tag="$1" file="$2"
  check_py "$tag: a blank with a mark on it in the last cell keeps the cell, a plain blank there has the border" "$file" <<PY
x = [l for l in lines if "xxxx" in l]
y = [l for l in lines if "yyyy" in l]
ok = (len(x) == 1 and len(y) == 1 and x[0].rstrip().endswith("x \u0301") and "│" not in x[0][70:]
      and y[0].rstrip().endswith("y│"))
detail = "%r %r\n%s" % (x, y, text)
PY
}

# Inline hints, and ghost text at a line's end that runs onto a row of its own: that row keeps its border.
case_13() {
  nbgen rbedge "$WORK/rbedge.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbedge.ipynb 80 60 "z = 1"
  render_quiet
  lua_cmd 'local ns = vim.api.nvim_create_namespace("cbx_hint") _G.__hint = function(text, col) vim.api.nvim_buf_clear_namespace(0, ns, 0, -1) vim.api.nvim_buf_set_extmark(0, ns, vim.fn.search("^h = ", "n") - 1, col, { virt_text = { { text, "Comment" } }, virt_text_pos = "inline" }) end'
  lua_cmd '__hint(" -> str", 72)'
  settle_cap "$WORK/c13_hint.txt"
  check_py "a hint's own blank in the last cell: that row ends in the border, and shows the hint up to it" "$WORK/c13_hint.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "->" in l]
ok = len(r) == 1 and "".join(rows[r[0]][:79]).rstrip().endswith("->") and last(r[0]) == "│"
detail = "rows with the hint %r\n%s" % (r, text)
PY
  check_py "the row with the hint's text after the blank ends in the border too" "$WORK/c13_hint.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "str(1)" in l]
ok = len(r) == 1 and last(r[0]) == "│"
detail = "%r\n%s" % (r, text)
PY
  lua_cmd '__hint(" -> str", 69)'
  settle_cap "$WORK/c13_hint2.txt"
  check_py "the hint's text in the last cell: no border over it" "$WORK/c13_hint2.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "-> s" in l]
ok = len(r) == 1 and last(r[0]) == "r" and "│" not in "".join(rows[r[0]][70:])
detail = "%r\n%s" % (r, text)
PY
  lua_cmd 'vim.api.nvim_buf_set_extmark(0, vim.api.nvim_create_namespace("cbx_hint"), vim.fn.search("^w = ", "n") - 1, 72, { virt_text = { { "HHHHH", "Comment" } }, virt_text_pos = "inline" })'
  settle_cap "$WORK/c13_behind.txt"
  check_py "a hint over a row end with one character behind it: that row ends in the border, the hint keeps the row before" "$WORK/c13_behind.txt" <<PY
$RB_CHECK
a = [i for i, l in enumerate(lines) if "dddd" in l]
b = [i for i, l in enumerate(lines) if "HHHH-" in l]
ok = len(a) == 1 and len(b) == 1 and b[0] == a[0] + 1 and last(a[0]) == "H" and last(b[0]) == "│"
detail = "%r %r\n%s" % (a, b, text)
PY
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_hint"), 0, -1)'
  lua_cmd '_G.__ghost = function(text) local ns = vim.api.nvim_create_namespace("cbx_hint") vim.api.nvim_buf_clear_namespace(0, ns, 0, -1) local l = vim.fn.search("^v = ", "n") - 1 vim.api.nvim_buf_set_extmark(0, ns, l, 70, { virt_text = { { text, "Comment" } }, virt_text_pos = "inline" }) end'
  lua_cmd '__ghost(("G"):rep(12))'
  settle_cap "$WORK/c13_ghost.txt"
  check_py "ghost text at a line's end, onto a row of its own: that row ends in the border, the line's row in the text" "$WORK/c13_ghost.txt" <<PY
$RB_CHECK
a = [i for i, l in enumerate(lines) if "ffff" in l]
ok = len(a) == 1 and last(a[0]) == "G" and "".join(rows[a[0] + 1]).count("G") == 9 and last(a[0] + 1) == "│"
detail = "%r\n%s" % (a, text)
PY
  lua_cmd '__ghost(("G"):rep(75))'
  settle_cap "$WORK/c13_ghost2.txt"
  check_py "ghost text that fills the next row, whose head is the showbreak cell: no border over its last character" "$WORK/c13_ghost2.txt" <<PY
$RB_CHECK
a = [i for i, l in enumerate(lines) if "ffff" in l]
ok = len(a) == 1 and "".join(rows[a[0] + 1]).count("G") == 72 and last(a[0] + 1) == "G"
detail = "%r\n%s" % (a, text)
PY
  lua_cmd '__ghost(("计"):rep(20))'
  settle_cap "$WORK/c13_ghost3.txt"
  check_py "double-width ghost text: the character over the row end moves whole, and its last row ends in the border" "$WORK/c13_ghost3.txt" <<PY
$RB_CHECK
a = [i for i, l in enumerate(lines) if "ffff" in l]
ok = len(a) == 1 and "".join(rows[a[0] + 1]).count("计") == 19 and last(a[0] + 1) == "│"
detail = "%r\n%s" % (a, text)
PY
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_hint"), 0, -1)'
  settle_cap "$WORK/c13_mark.txt"
  rb_mark_rows "a row of its own" "$WORK/c13_mark.txt"
  lua_cmd 'vim.wo.wrap = false'
  settle_cap "$WORK/c13_nw.txt"
  rb_mark_rows "nowrap" "$WORK/c13_nw.txt"
  check_py "nowrap: the double-width character that starts in the last cell leaves the border, not a filler" "$WORK/c13_nw.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if l[7:9] == "n "]
ok = len(r) == 1 and last(r[0]) == "│" and rows[r[0]][W - 2] == "b"
detail = "%r\n%s" % (r, text)
PY
  check_py "nowrap: a string of them, the 73rd cell starts one: the same" "$WORK/c13_nw.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "世世世" in l]
ok = len(r) == 1 and last(r[0]) == "│"
detail = "%r\n%s" % (r, text)
PY
  lua_cmd 'vim.cmd("normal! 1zl")'
  settle_cap "$WORK/c13_nw1.txt"
  check_py "nowrap scrolled one cell: that string fills the row to the edge, no border over it" "$WORK/c13_nw1.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "世世世" in l]
ok = len(r) == 1 and rows[r[0]][W - 2] == "世" and last(r[0]) == ""
detail = "%r\n%s" % (r, text)
PY
  lua_cmd 'vim.cmd("normal! 1zl")'
  settle_cap "$WORK/c13_nw2.txt"
  check_py "nowrap scrolled two: the filler again, and the border" "$WORK/c13_nw2.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "世世世" in l]
ok = len(r) == 1 and last(r[0]) == "│"
detail = "%r\n%s" % (r, text)
PY
  lua_cmd 'vim.wo.wrap = true'
  quit_nb
}

# A real inlay hint: vim.lsp.inlay_hint sets its marks in its own provider's on_win, which runs after
# the right border's when the module loads after the plugin, as it does when a server attaches or a
# toggle touches it. __inlay starts an in-process server that answers as basedpyright does.
rb_inlay_lua() {
  cat > "$WORK/rbinlay.lua" <<'LUA'
local function hints_for(buf)
  local out = {}
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l:match("^def .*:$") then
      out[#out + 1] = { position = { line = i - 1, character = #l - 1 }, label = "-> None", kind = 1, paddingLeft = true }
    end
    local name = l:match("^([%w_]+) = [%w_]+%(")
    if name then
      out[#out + 1] = { position = { line = i - 1, character = #name }, label = ": DataFrame", kind = 1 }
    end
  end
  return out
end
local function server(dispatchers)
  local closing = false
  return {
    request = function(method, params, callback)
      if method == "initialize" then
        callback(nil, { capabilities = { inlayHintProvider = true, textDocumentSync = 1 } })
      elseif method == "textDocument/inlayHint" then
        vim.schedule(function() callback(nil, hints_for(vim.uri_to_bufnr(params.textDocument.uri))) end)
      elseif method == "shutdown" then
        callback(nil, nil)
      end
      return true, 1
    end,
    notify = function(method) if method == "exit" then dispatchers.on_exit(0, 15) end end,
    is_closing = function() return closing end,
    terminate = function() closing = true end,
  }
end
function _G.__inlay()
  __rec("inlay module loaded " .. tostring(package.loaded["vim.lsp.inlay_hint"] ~= nil))
  local buf = vim.api.nvim_get_current_buf()
  vim.lsp.start({ name = "fakepy", cmd = server, root_dir = vim.fn.getcwd() }, { bufnr = buf })
  vim.lsp.inlay_hint.enable(true, { bufnr = buf })
end
LUA
}

case_15() {
  rb_inlay_lua
  nbgen rbinlay "$WORK/rbinlay.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbinlay.ipynb 80 24 "import pandas"
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/rbinlay.lua')"
  lua_cmd '__inlay()'
  check_py "the hint module loads after the plugin: its on_win runs after the right border's" "$WORK/rec" <<PY
c = [l for l in lines if l.startswith("inlay module loaded")]
ok = c == ["inlay module loaded false"]
detail = "%r" % c
PY
  wait_screen 'any("-> N" in l for l in lines)' 10 || fail_later "the hints never arrived"
  settle_cap "$WORK/c15_first.txt"
  check_py "the paint that brings the hints: a source character in the last cell keeps it" "$WORK/c15_first.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "the_experiments(history, s=0)" in l]
ok = len(r) == 1 and last(r[0]) == ":" and "│" not in "".join(rows[r[0]][70:])
detail = "%r\n%s" % (r, text)
PY
  check_py "a hint's letter keeps the last cell, and the rest of it on the next row has the border" "$WORK/c15_first.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "this_experiment(history, seed=0)" in l]
ok = len(r) == 1 and last(r[0]) == "o" and "".join(rows[r[0] + 1][7:12]).strip() == "ne:" and last(r[0] + 1) == "│"
detail = "%r\n%s" % (r, text)
PY
  check_py "a line a hint leaves room on has its border" "$WORK/c15_first.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "the_experiment(history, s=0)" in l]
ok = len(r) == 1 and last(r[0]) == "│"
detail = "%r\n%s" % (r, text)
PY
  check_py "the rows a hint made of a call have their border" "$WORK/c15_first.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "total: DataFrame" in l]
ok = len(r) == 1 and last(r[0] + 1) == "│"
detail = "%r\n%s" % (r, text)
PY
  k j; k k
  settle_cap "$WORK/c15_jk.txt"
  lua_cmd 'vim.cmd("redraw!")'
  settle_cap "$WORK/c15_full.txt"
  check_py "nothing changes on a key or on a full redraw: the first paint was right" "$WORK/c15_full.txt" <<PY
first = open("$WORK/c15_first.txt", encoding="utf-8").read().split("\n")
moved = open("$WORK/c15_jk.txt", encoding="utf-8").read().split("\n")
# the bar in the first column follows the selection, and the last row is the command line
strip = lambda rows: [r[1:] for r in rows if not r.startswith(":")]
ok = strip(lines) == strip(first) == strip(moved)
detail = "first\n%s\nfull\n%s" % ("\n".join(first), text)
PY
  rb_capture "$WORK/c15_off.txt" "$WORK/c15_on.txt"
  rb_compare "inlay hints" "$WORK/c15_off.txt" "$WORK/c15_on.txt" 80 10
  quit_nb
}

# Typing on a page with marks. A line with a hint or end-of-line text is kept by its text and its
# marks, and one that cannot reach the last column takes no walk at all.
case_16() {
  rb_keys_lua
  rb_type_page code 120 60 2 inline
  rb_type_page code 80 40 2 inline
  rb_type_page code 200 55 2 inline
  rb_type_page ascii 80 60 2 inline
  rb_type_page cjk 200 55 2 inline
  rb_type_page code 120 60 2 eol
  rb_type_page ascii 80 60 2 eol
  rb_scroll_page ascii 240 70 2.5 hints
  rb_scroll_page ascii 380 100 3.5 hints
}

# End-of-line text as vim.diagnostic draws it: a cell past the line's end, 'spacing' blanks, then the
# message, at a priority over the border's. Its blanks must not take the border's place.
case_17() {
  nbgen rbdiag "$WORK/rbdiag.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbdiag.ipynb 80 40 "import foo"
  render_quiet
  lua_cmd 'vim.diagnostic.config({ virtual_text = { spacing = 4 }, signs = false, underline = false })'
  lua_cmd 'local b = 0 local d = {} for i, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do if l:match("^d%d%d = ") or l:match("^import") then d[#d + 1] = { lnum = i - 1, col = 0, message = "Import or name could not be resolved", severity = 1 } end end vim.diagnostic.set(vim.api.nvim_create_namespace("cbx_diag"), vim.api.nvim_get_current_buf(), d)'
  settle_cap "$WORK/c17_on0.txt"
  check_py "a diagnostic on a line of 70 cells: its blanks reach the last cell, and the border is there" "$WORK/c17_on0.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "d70 = " in l]
ok = len(r) == 1 and last(r[0]) == "│"
detail = "%r\n%s" % (r, text)
PY
  check_py "on a line of 67 cells the message's mark is in the last cell: it stays" "$WORK/c17_on0.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "d67 = " in l]
ok = len(r) == 1 and last(r[0]) == "■"
detail = "%r\n%s" % (r, text)
PY
  check_py "on a line of 60 cells the message runs to the window's edge, and no border is over it" "$WORK/c17_on0.txt" <<PY
$RB_CHECK
r = [i for i, l in enumerate(lines) if "d60 = " in l]
ok = len(r) == 1 and last(r[0]) == "t"
detail = "%r\n%s" % (r, text)
PY
  rb_capture "$WORK/c17_off.txt" "$WORK/c17_on.txt"
  rb_compare "diagnostics" "$WORK/c17_off.txt" "$WORK/c17_on.txt" 80 15
  quit_nb
}


# SGR_PY: cells of a capture taken with the color escapes: sgr_cells(row, style) lists (character, style) per display
# cell, the style the foreground, the background and the attributes in force (from `style` at the row's start), and the
# style at its end; a wide character's second cell is "". tmux writes a capture's escapes as changes from the cell
# before, the last cell of the row above included, so style_at(lines, r, col) reads the rows above r first.
SGR_PY='
import re, unicodedata
def plain(row): return re.sub(r"\x1b\[[0-9;:?]*[A-Za-z]", "", row)
def sgr_cells(row, style=(None, None, frozenset())):
    out, i = [], 0
    fg, bg, at = style
    while i < len(row):
        m = re.match(r"\x1b\[([0-9;:]*)m", row[i:])
        if m:
            ps = re.split(r"[;:]", m.group(1)) if m.group(1) else ["0"]
            j = 0
            while j < len(ps):
                p = int(ps[j] or 0)
                if p == 0: fg, bg, at = None, None, frozenset()
                elif p in (1, 2, 3, 4, 5, 7, 8, 9): at = at | {p}
                elif 20 < p < 30: at = at - {p - 20}
                elif 30 <= p <= 37 or 90 <= p <= 97: fg = ("c", p)
                elif 40 <= p <= 47 or 100 <= p <= 107: bg = ("c", p)
                elif p == 39: fg = None
                elif p == 49: bg = None
                elif p in (38, 48):
                    if ps[j + 1] == "2": val = ("2",) + tuple(ps[j + 2:j + 5]); j += 4
                    else: val = ("5", ps[j + 2]); j += 2
                    if p == 38: fg = val
                    else: bg = val
                j += 1
            i += m.end()
            continue
        m = re.match(r"\x1b\[[0-9;?]*[A-Za-z]", row[i:])
        if m:
            i += m.end()
            continue
        ch = row[i]
        out.append((ch, (fg, bg, at)))
        if unicodedata.east_asian_width(ch) in ("W", "F"):
            out.append(("", (fg, bg, at)))
        i += 1
    return out, (fg, bg, at)
def style_at(lines, r, col):
    style = (None, None, frozenset())
    for row in lines[:r]:
        style = sgr_cells(row, style)[1]
    cells = sgr_cells(lines[r], style)[0]
    return cells[col] if col < len(cells) else (" ", style)
'

# rb_float_lua: the helper the cases of float rows use. __g(name, off[, hl[, n]]) puts ghost text of n cells (85 if
# not given) in group hl (Comment if not given) at the end of the line "name = ...": blanks at every other cell, from
# the first (off 0) or the second (off 1), so that of two lines one has a blank on the middle row's last cell and the
# other a letter, whatever the head is.
rb_float_lua() {
  lua_cmd '_G.__g = function(name, off, hl, n) local ns = vim.api.nvim_create_namespace("cbx_float") local l = vim.fn.search("^" .. name .. " = ", "n") - 1 local t = {} for i = 1, n or 85 do t[i] = ((i + off) % 2 == 0) and "H" or " " end vim.api.nvim_buf_set_extmark(0, ns, l, #vim.api.nvim_buf_get_lines(0, l, l + 1, false)[1], { virt_text = { { table.concat(t), hl or "Comment" } }, virt_text_pos = "inline" }) end'
}
# rb_nwins TAG: how many windows nvim has now (floats too), as "nwins TAG N" in $WORK/rec
rb_nwins() { lua_cmd '__rec("nwins '"$1"' " .. #vim.api.nvim_list_wins())'; }
rb_nwins_is() { grep "^nwins $1 " "$WORK/rec" | tail -1 | cut -d' ' -f3; }
# rb_nwins_until TAG N SECS: rb_nwins TAG every 0.2 s until nvim has N windows, for at most SECS (a wait for floats that are
# due to close, which ends as soon as they are; the check after it reads the last count)
rb_nwins_until() {
  local end=$((SECONDS + $3))
  while :; do
    rb_nwins "$1"
    [ "$(rb_nwins_is "$1")" = "$2" ] && return 0
    [ "$SECONDS" -ge "$end" ] && return 1
    sleep 0.2
  done
}
# rb_float_shown TAG: how many of the border's floats are shown now, as "fshown TAG N" in $WORK/rec
rb_float_shown() { lua_cmd 'local n = 0 for _, w in ipairs(vim.api.nvim_list_wins()) do local st = require("jupynvim.notebook.rborder_float")._state(w) for _, f in ipairs(st and st.pool or {}) do if f.shown and vim.api.nvim_win_is_valid(f.win) and not vim.api.nvim_win_get_config(f.win).hide then n = n + 1 end end end __rec("fshown '"$1"' " .. n)'; }

# rb_float_stays LINE COLS: a float is shown over the middle row of LINE (80 columns wide, COLS) and nothing is sent to nvim for 6 s
# (24 captures 0.25 s apart, between two counts of the windows): the row under LINE ends in the border in every capture, no
# window closes, and no timer runs while a float is shown (a float is in use for as long as it is shown, whether or not
# anything redraws its window: rborder_float.lua, "closed two to three seconds after the last of them was hidden")
rb_float_stays() {
  local i
  rb_nwins stay0
  for i in $(seq 1 24); do capen > "$WORK/stay_$i.txt"; sleep 0.25; done
  rb_nwins stay1
  lua_cmd '__rec("ftimer " .. tostring(require("jupynvim.notebook.rborder_float")._timer_on()))'
  check_py "a float shown stays while nothing redraws (6 s): the row under its line ends in the border in all 24 captures and no window closed" "$WORK/stay_24.txt" <<PY
import re
seq = ""
for i in range(1, 25):
    rows = [re.sub(r"\x1b\[[0-9;:?]*[A-Za-z]", "", l) for l in open("$WORK/stay_%d.txt" % i, encoding="utf-8").read().split("\n")]
    hit = [k for k, l in enumerate(rows) if "$1" in l]
    if len(hit) != 1 or hit[0] + 1 >= len(rows):
        seq += "?"
        continue
    cell = rows[hit[0] + 1][$2 - 1:$2]
    seq += "#" if cell == "│" else ("." if cell in (" ", "") else cell)
w0, w1 = int("$(rb_nwins_is stay0)"), int("$(rb_nwins_is stay1)")
ok = seq == "#" * 24 and w0 == w1 and w1 >= 2
detail = "the float's cell in each capture (# border, . blank): %s; windows %d then %d" % (seq, w0, w1)
PY
  check_py "no timer runs while a float is shown" "$WORK/stay_24.txt" <<PY
rec = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("ftimer ")]
ok = rec and rec[-1] == "ftimer false"
detail = "the timer's state: %r" % rec
PY
}

# rb_float_kept NAME: a second on, then (6 s at most) until the screen shows the row under the line "ga80 = " ending in the
# border, a capture with nothing sent to nvim: that row ends in the border (the floats a command closed or hid are back)
rb_float_kept() {
  local f="$WORK/c24_kept_$RANDOM.txt"
  sleep 1
  wait_screen "(lambda h: len(h) == 1 and len(lines) > h[0] + 1 and lines[h[0] + 1][79:80] == '│')([i for i, l in enumerate(lines) if 'ga80 = ' in l])" 6
  settle_cap "$f" capen
  check_py "$1" "$f" <<PY
$SGR_PY
hit = [i for i, l in enumerate(lines) if "ga80 = " in plain(l)]
cell = plain(lines[hit[0] + 1])[79:80] if len(hit) == 1 and hit[0] + 1 < len(lines) else None
ok = cell == "│"
detail = "line ga80 found at %r, the cell under it %r" % (hit, cell)
PY
}

# Ghost text that runs over two row ends: the row between holds no byte of the line, so no mark lands there.
case_18() {
  local cols
  for cols in 80 60; do
    nbgen rbfloat "$WORK/rbfloat.ipynb"
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    open_nb rbfloat.ipynb "$cols" 40 "zz1 = 1"
    render_quiet
    rb_nwins "$cols-before"
    rb_float_lua
    lua_cmd '__g("ga'"$cols"'", 0) __g("gb'"$cols"'", 1)'
    rb_capture "$WORK/c18_${cols}_off.txt" "$WORK/c18_${cols}_on.txt"
    rb_compare "ghost text over two row ends at $cols columns" "$WORK/c18_${cols}_off.txt" "$WORK/c18_${cols}_on.txt" "$cols" 6
    rb_nwins "$cols-with"
    check_py "$cols columns: windows were made only for the rows that need one (floats, two at most)" "$WORK/c18_${cols}_on.txt" <<PY
n0, n1 = int("$(rb_nwins_is "$cols-before")"), int("$(rb_nwins_is "$cols-with")")
ok = n0 == 1 and 2 <= n1 <= 3
detail = "windows before %d, with the ghost text %d" % (n0, n1)
PY
    # the colors of the float's cell: those of a border mark on the same line, in command mode and in edit mode
    # on the cursor line (where 'cursorline' paints the rows of the line)
    rb_float_colors "$cols" cmd
    lua_cmd 'vim.wo.cursorline = true vim.wo.cursorlineopt = "both" vim.api.nvim_set_hl(0, "FloatBorder", { fg = 0x808080 })'
    k Enter
    lua_cmd 'vim.fn.search("^ga'"$cols"' = ", "w") vim.cmd("redraw")'
    rb_float_colors "$cols" edit
    k Escape
    # a smooth scroll into the line
    lua_cmd 'vim.wo.smoothscroll = true vim.cmd("normal! gg") vim.cmd("redraw")'
    k C-e
    k C-e
    rb_capture "$WORK/c18_${cols}_off2.txt" "$WORK/c18_${cols}_on2.txt"
    rb_compare "ghost text, a smooth scroll in, $cols columns" "$WORK/c18_${cols}_off2.txt" "$WORK/c18_${cols}_on2.txt" "$cols" 3
    quit_nb
  done

  # A winbar ('winbar' set, or a winbar plugin): a float relative to the window is placed from its first text row,
  # below the winbar, so the rows are counted from there, and only the text area's rows take one. A run of floats
  # down to the window's last text row (ghost text of 400 cells, a window below, the notebook 6 rows high) leaves the
  # statusline under it whole; its last cell is a blank ('statusline' %t)
  nbgen rbfloat "$WORK/rbfloat.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbfloat.ipynb 80 40 "zz1 = 1"
  render_quiet
  lua_cmd 'vim.o.winbar = "WINBAR-TOP" vim.o.statusline = "%t" vim.cmd("redraw!")'
  rb_float_lua
  lua_cmd '__g("ga80", 0) __g("gb80", 1)'
  rb_capture "$WORK/c18_wb_off.txt" "$WORK/c18_wb_on.txt"
  rb_compare "with a winbar: ghost text over two row ends at 80 columns" "$WORK/c18_wb_off.txt" "$WORK/c18_wb_on.txt" 80 6
  lua_cmd 'local ns = vim.api.nvim_create_namespace("cbx_float") vim.api.nvim_buf_clear_namespace(0, ns, 0, -1) __g("ga80", 0, "Comment", 400) vim.cmd("belowright new") vim.api.nvim_buf_set_lines(0, 0, -1, false, { "below window line one", "below window line two" }) vim.cmd("wincmd p") vim.cmd("resize 6") vim.cmd("normal! gg") vim.cmd("redraw!")'
  rb_capture "$WORK/c18_wbs_off.txt" "$WORK/c18_wbs_on.txt"
  rb_compare "with a winbar: a run of floats down to the window's last text row" "$WORK/c18_wbs_off.txt" "$WORK/c18_wbs_on.txt" 80 4
  check_py "with a winbar: the statusline under that run, and every row below it, are the same with the border on and off" "$WORK/c18_wbs_on.txt" <<PY
off = open("$WORK/c18_wbs_off.txt", encoding="utf-8").read().split("\n")
on = open("$WORK/c18_wbs_on.txt", encoding="utf-8").read().split("\n")
st = [i for i, l in enumerate(off) if "rbfloat.ipynb" in l]
ok = len(st) == 1 and off[st[0]].rstrip().endswith("rbfloat.ipynb") and on[st[0]:-2] == off[st[0]:-2]
detail = "statusline row %r\n       off %r\n       on  %r" % (st, off[st[0]] if st else None, on[st[0]] if st else None)
PY
  quit_nb

  # The float's colors follow the groups they come from, as a mark's do: the border group sets no background here, so
  # a cell's background is the window's own (Normal, NormalNC in a window that is not the current one, what
  # 'winhighlight' maps Normal to, CursorLine on the rows 'cursorline' paints)
  nbgen rbfloatcul "$WORK/rbfloat.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbfloat.ipynb 80 40 "zz1 = 1"
  render_quiet
  local RB_HL='vim.api.nvim_set_hl(0, "Normal", { fg = 0xd0d0d0, bg = 0x202020 }) vim.api.nvim_set_hl(0, "NormalNC", { fg = 0xd0d0d0, bg = 0x101010 }) vim.api.nvim_set_hl(0, "CursorLine", { bg = 0x403020 }) vim.api.nvim_set_hl(0, "FloatBorder", { fg = 0x808080 })'
  lua_cmd "$RB_HL"
  rb_float_lua
  # hb80 has a hint of priority 65535 at its '-' (byte 72) that runs over the first row end: the row behind it holds the
  # hint's tail and the '-', a byte no mark can stand on (none outranks the hint), and ends blank ('linebreak' moves the
  # word on), so that row of the line's own bytes has a float too (R33)
  lua_cmd '__g("ga80", 0) __g("gb80", 1) local l = vim.fn.search("^hb80=", "n") - 1 vim.api.nvim_buf_set_extmark(0, vim.api.nvim_create_namespace("cbx_float"), l, 72, { virt_text = { { "HHHHH", "Comment" } }, virt_text_pos = "inline", priority = 65535 })'
  rb_float_colors 80 groups
  rb_float_bg "the float's background is the window's Normal" "ga80 = " 1 202020
  # a colorscheme change: it clears the groups made for the floats, and the floats take the new scheme's colors
  lua_cmd 'vim.cmd("colorscheme habamax") vim.cmd("redraw!")'
  rb_float_colors 80 scheme
  # the same colorscheme loaded again: the colors it sets are the ones the floats' groups were made from, but it has
  # cleared those groups
  lua_cmd 'vim.cmd("colorscheme habamax") vim.cmd("redraw!")'
  rb_float_colors 80 rescheme
  # highlights set with no colorscheme (a plugin that sets FloatBorder or Normal as it loads, :hi by hand)
  lua_cmd 'vim.cmd("colorscheme default") vim.cmd("redraw!")'
  lua_cmd "$RB_HL"' vim.cmd("redraw!")'
  # the capture comes seconds after the redraw on a loaded host, and a float shown stays: 4 s with nothing redrawn
  sleep 4
  rb_float_colors 80 sethl
  rb_float_bg "after highlights set with no colorscheme, the float's background is the new Normal" "ga80 = " 1 202020
  # ghost text in a group a plugin defines with default = true in its ColorScheme handler (as plugins define their
  # ghost text and hint groups), which reads back with default = true: after a colorscheme, a highlight set with no
  # colorscheme (FloatBorder) still reaches the float over its blank (a group set with default = true over one that
  # has attributes keeps them)
  lua_cmd 'vim.api.nvim_create_autocmd("ColorScheme", { callback = function() vim.api.nvim_set_hl(0, "CbxGhostDef", { fg = 0x9090c0, default = true }) end }) vim.api.nvim_set_hl(0, "CbxGhostDef", { fg = 0x9090c0, default = true }) local l = vim.fn.search("^ga80 = ", "n") - 1 vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_float"), l, l + 1) __g("ga80", 0, "CbxGhostDef") vim.cmd("redraw!")'
  lua_cmd 'vim.cmd("colorscheme default") vim.cmd("redraw!")'
  lua_cmd 'vim.api.nvim_set_hl(0, "FloatBorder", { fg = 0x3399ff }) vim.cmd("redraw!")'
  settle_cap "$WORK/c18_ghostdef.txt" capen
  check_py "ghost text in a group a ColorScheme handler sets with default = true: after a colorscheme, FloatBorder set with no colorscheme reaches the float" "$WORK/c18_ghostdef.txt" <<PY
$SGR_PY
hit = [i for i, l in enumerate(lines) if "ga80 = " in plain(l)]
fl = style_at(lines, hit[0] + 1, 79) if len(hit) == 1 else None
beside = style_at(lines, hit[0] + 1, 78) if len(hit) == 1 else None
ok = fl is not None and fl[0] == "│" and fl[1][0] == ("2", "51", "153", "255") and fl[1][1] == beside[1][1]
detail = "float %r beside %r, want the fg 3399ff over the background beside it" % (fl, beside)
PY
  lua_cmd "$RB_HL"' local l = vim.fn.search("^ga80 = ", "n") - 1 vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_float"), l, l + 1) __g("ga80", 0) vim.cmd("redraw!")'
  # a window that is not the current one: NormalNC
  lua_cmd 'vim.cmd("belowright 3new") vim.cmd("redraw!")'
  rb_float_colors 80 noncurrent
  rb_float_bg "in a window that is not the current one, the float's background is NormalNC" "ga80 = " 1 101010
  # and after 4 s in which nothing redraws it: a float shown is in use, whatever the window
  sleep 4
  rb_float_bg "in a window that is not the current one, after 4 s of nothing" "ga80 = " 1 101010
  lua_cmd 'vim.cmd("close") vim.cmd("redraw!")'
  # a 'winhighlight' that maps Normal
  lua_cmd 'vim.api.nvim_set_hl(0, "CbxWinNormal", { fg = 0xd0d0d0, bg = 0x302010 }) vim.wo.winhighlight = "Normal:CbxWinNormal" vim.cmd("redraw!")'
  rb_float_colors 80 winhl
  rb_float_bg "with 'winhighlight' Normal:CbxWinNormal, the float's background is that group's" "ga80 = " 1 302010
  # the groups are read as the global table has them, whatever window a redraw is drawing: redraws of a window that
  # maps Normal make none of them again
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") local n0 = BF._refreshes for i = 1, 10 do vim.cmd("redraw!") end __rec("refreshes " .. (BF._refreshes - n0))'
  check_py "ten redraws of a window whose 'winhighlight' maps Normal set the floats' groups again no time" "$WORK/rec" <<PY
r = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("refreshes ")][-1]
ok = r == "refreshes 0"
detail = r
PY
  lua_cmd 'vim.wo.winhighlight = "" vim.cmd("redraw!")'
  # a highlight namespace another plugin sets on the window (nvim_win_set_hl_ns, as window dimming plugins do): its
  # Normal is the window's, and the groups it does not define are the global ones
  lua_cmd 'local ns = vim.api.nvim_create_namespace("cbx_dim") vim.api.nvim_set_hl(ns, "Normal", { fg = 0xd0d0d0, bg = 0x0a0a30 }) vim.api.nvim_win_set_hl_ns(0, ns) vim.cmd("redraw!")'
  rb_float_colors 80 winns
  rb_float_bg "with a highlight namespace set on the window, the float's background is that namespace's Normal" "ga80 = " 1 0a0a30
  lua_cmd 'vim.api.nvim_win_set_hl_ns(0, 0) vim.cmd("redraw!")'
  # a window with its own 'winhighlight' (as a file tree's sidebar has) drawn before the notebook's: its Normal is
  # not the notebook's
  lua_cmd 'vim.api.nvim_set_hl(0, "CbxSide", { fg = 0xd0d0d0, bg = 0x600000 }) vim.cmd("topleft 4new") vim.wo.winhighlight = "Normal:CbxSide" _G.__side = vim.api.nvim_get_current_win() vim.cmd("wincmd p") vim.cmd("redraw!")'
  rb_float_colors 80 side
  rb_float_bg "below a window with its own 'winhighlight', the float's background is the notebook's Normal" "ga80 = " 1 202020
  lua_cmd 'vim.api.nvim_win_close(_G.__side, true) vim.cmd("redraw!")'
  # 'cursorline' on the cursor's line (edit mode turns it on): every row of it with "both", also in a window that is
  # not the current one; with "screenline" only the cursor's own row, which on hb80's '-' is the row of the float
  k Enter
  lua_cmd 'vim.wo.cursorlineopt = "both" vim.fn.search("^ga80 = ", "w") vim.cmd("belowright 3new") vim.cmd("redraw!")'
  rb_float_bg "cursorlineopt both, the window not the current one: the float on the cursor line has CursorLine" "ga80 = " 1 403020
  lua_cmd 'vim.cmd("close") vim.wo.cursorlineopt = "screenline" vim.fn.search("^ga80 = ", "w") vim.cmd("redraw")'
  rb_float_bg "cursorlineopt screenline, the cursor on the line's first row: its float row has no CursorLine" "ga80 = " 1 202020
  lua_cmd 'vim.fn.cursor(vim.fn.search("^hb80=", "nw"), 73) vim.cmd("redraw")'
  rb_float_bg "cursorlineopt screenline, the cursor on the float's own row: the float has CursorLine" "hb80=" 1 403020
  lua_cmd 'vim.cmd("belowright 3new") vim.cmd("redraw!")'
  rb_float_bg "cursorlineopt screenline in a window that is not the current one: the float on the cursor's row has CursorLine" "hb80=" 1 403020
  # with a winbar the cursor's row is counted from the first text row, below it
  lua_cmd 'vim.cmd("close") vim.wo.winbar = "WINBAR-TOP" vim.cmd("redraw!")'
  rb_float_bg "with a winbar, cursorlineopt screenline, the cursor on the float's own row: the float has CursorLine" "hb80=" 1 403020
  lua_cmd 'vim.wo.winbar = "" vim.cmd("redraw!")'
  # right_align text of another plugin that ends in a blank at the row's last cell (a float over it): text drawn with
  # hl_mode "replace", the default, has its own colors over the window's and no CursorLine; with "combine" the cursor
  # line's background is under it
  lua_cmd 'local ns = vim.api.nvim_create_namespace("cbx_float") vim.api.nvim_buf_set_extmark(0, ns, vim.fn.search("^zz2 = ", "nw") - 1, 0, { virt_text = { { "RRRRR ", "Comment" } }, virt_text_pos = "right_align" }) vim.api.nvim_buf_set_extmark(0, ns, vim.fn.search("^zz3 = ", "nw") - 1, 0, { virt_text = { { "CCCCC ", "Comment" } }, virt_text_pos = "right_align", hl_mode = "combine" }) vim.wo.cursorlineopt = "both" vim.fn.search("^zz2 = ", "w") vim.cmd("redraw")'
  rb_float_bg "cursorlineopt both, the cursor on a line whose right_align text ends in a blank: the float over it has no CursorLine, as the text has none" "zz2 = " 0 202020
  lua_cmd 'vim.fn.search("^zz3 = ", "w") vim.cmd("redraw")'
  rb_float_bg "the same text drawn with hl_mode combine: the float over it has CursorLine, as the text has" "zz3 = " 0 403020
  quit_nb
  # two notebooks, one above the other, the top one's window mapping Normal (and NormalNC): a highlight set with no
  # colorscheme sets the floats' groups again in the redraw of the top window, and the bottom notebook's floats keep
  # the global Normal
  nbgen rbfloatcul "$WORK/rbfloat.ipynb"
  nbgen rbfloatcul "$WORK/rbfloat2.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbfloat.ipynb 80 60 "zz1 = 1"
  render_quiet
  lua_cmd "$RB_HL"
  rb_float_lua
  lua_cmd '__g("ga80", 0)'
  k ":aboveleft split $WORK/rbfloat2.ipynb" Enter
  wait_screen "sum('ga80 = ' in l for l in lines) == 2" 15
  render_quiet
  lua_cmd '__g("ga80", 0) vim.api.nvim_set_hl(0, "CbxWinNormal", { fg = 0xd0d0d0, bg = 0x302010 }) vim.wo.winhighlight = "Normal:CbxWinNormal,NormalNC:CbxWinNormal" vim.cmd("wincmd j") vim.cmd("redraw!")'
  sleep 1
  lua_cmd 'vim.api.nvim_set_hl(0, "FloatBorder", { fg = 0x909090 }) vim.cmd("redraw!")'
  rb_float_bg "two notebooks, the top window mapping Normal: after a highlight set with no colorscheme its float has its Normal" "ga80 = " 1 302010 909090 0
  rb_float_bg "and the bottom notebook's float has the global Normal" "ga80 = " 1 202020 909090 1
  quit_nb
  # a highlight namespace set on the window and its own 'winhighlight' too, in either order: Neovim draws with the
  # namespace as it has its groups then, and the float takes what is drawn beside it
  local order
  for order in ns-then-winhl winhl-then-ns; do
    nbgen rbfloatcul "$WORK/rbfloat.ipynb"
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    open_nb rbfloat.ipynb 80 40 "zz1 = 1"
    render_quiet
    lua_cmd "$RB_HL"' vim.api.nvim_set_hl(0, "CbxWinNormal", { fg = 0xd0d0d0, bg = 0x302010 }) _G.__dim = vim.api.nvim_create_namespace("cbx_dim") vim.api.nvim_set_hl(_G.__dim, "Normal", { fg = 0xd0d0d0, bg = 0x0a0a30 })'
    rb_float_lua
    lua_cmd '__g("ga80", 0)'
    if [ "$order" = ns-then-winhl ]; then
      lua_cmd 'vim.api.nvim_win_set_hl_ns(0, _G.__dim) vim.wo.winhighlight = "Normal:CbxWinNormal" vim.cmd("redraw!")'
    else
      lua_cmd 'vim.wo.winhighlight = "Normal:CbxWinNormal" vim.api.nvim_win_set_hl_ns(0, _G.__dim) vim.cmd("redraw!")'
    fi
    settle_cap "$WORK/c18_both_$order.txt" capen
    check_py "a namespace set on the window and its 'winhighlight' ($order): the float's background is the one drawn beside it" "$WORK/c18_both_$order.txt" <<PY
$SGR_PY
hit = [i for i, l in enumerate(lines) if "ga80 = " in plain(l)]
fl = style_at(lines, hit[0] + 1, 79) if len(hit) == 1 else None
beside = style_at(lines, hit[0] + 1, 78) if len(hit) == 1 else None
ok = fl is not None and fl[0] == "│" and fl[1][1] == beside[1][1]
detail = "float %r beside %r" % (fl, beside)
PY
    quit_nb
  done
}

# rb_float_bg NAME LINE ROW BG [FG [NTH]]: on the screen now, the row ROW (from 0) of the line that holds LINE (its
# NTH row that holds it from 0, or its only one) ends in the border's float (a "│" of the border's color, FG, 808080 if
# not given), whose background is BG (hex) and the one of the cell beside it, a cell of the same text over the same
# row. The capture's escapes carry over from row to row, as tmux writes them.
rb_float_bg() {
  local f="$WORK/c18_bg_$RANDOM.txt"
  settle_cap "$f" capen
  check_py "$1" "$f" <<PY
import re
def cells_of(rows):
    out, fg, bg = [], None, None
    for row in rows:
        cells, i = [], 0
        while i < len(row):
            m = re.match(r"\x1b\[([0-9;:]*)m", row[i:])
            if m:
                ps = re.split(r"[;:]", m.group(1)) if m.group(1) else ["0"]
                j = 0
                while j < len(ps):
                    p = int(ps[j] or 0)
                    if p == 0: fg, bg = None, None
                    elif p == 39: fg = None
                    elif p == 49: bg = None
                    elif p in (38, 48) and ps[j + 1] == "2":
                        v = "%02x%02x%02x" % tuple(int(x) for x in ps[j + 2:j + 5])
                        if p == 38: fg = v
                        else: bg = v
                        j += 4
                    j += 1
                i += m.end()
                continue
            m = re.match(r"\x1b\[[0-9;?]*[A-Za-z]", row[i:])
            if m:
                i += m.end()
                continue
            cells.append((row[i], fg, bg))
            i += 1
        out.append(cells)
    return out
rows = cells_of(lines)
plain = ["".join(c[0] for c in r) for r in rows]
hit = [i for i, p in enumerate(plain) if "$2" in p]
nth, fg = "${6:-}", "${5:-808080}"
if not (len(hit) == 1 or (nth and len(hit) > int(nth))):
    ok, detail = False, "line $2 not found as asked: %r" % hit
else:
    r = rows[hit[int(nth) if nth else 0] + $3]
    last, beside = r[-1], r[-2]
    ok = last[0] == "│" and last[1] == fg and last[2] == "$4" and beside[2] == "$4"
    detail = "the row's last two cells %r %r, want the border (%s) over %s" % (beside, last, fg, "$4")
PY
}

# rb_float_colors COLS MODE: the border mark takes the colors its group sets and the cell's for the rest (hl_mode
# combine), so a float must too: on line ga, whose first row and middle row both end in a hint's blank, the border
# cell of the middle row (the float) is in the colors of the first row's (a mark); in "edit" mode the border group
# sets no background and the cursor line's rows take 'cursorline' (read on line gb, which is not the cursor's)
rb_float_colors() {
  local cols="$1" mode="$2" f="$WORK/c18_${1}_${2}_sgr.txt"
  settle_cap "$f" capen
  check_py "$cols columns, $mode mode: the float's cell has the colors of a border mark over the same kind of cell" "$f" <<PY
$SGR_PY
W = $cols
res = {}
for name in ("ga", "gb"):
    hit = [i for i, l in enumerate(lines) if (name + str(W) + " = ") in plain(l)]
    if len(hit) != 1:
        res[name] = "line not found %r" % hit
        continue
    res[name] = [style_at(lines, r, W - 1) for r in range(hit[0], hit[0] + 3)]
bad = []
if any(isinstance(v, str) for v in res.values()):
    bad.append(repr(res))
else:
    ga = res["ga"]
    if not (ga[0][0] == "│" and ga[1][0] == "│"):
        bad.append("ga's first two rows should end in a border each: %r" % ga)
    elif ga[0][1] != ga[1][1]:
        bad.append("the float's cell %r is not in the colors of the mark over a hint's blank %r" % (ga[1][1], ga[0][1]))
    if "$mode" == "edit" and not bad:
        gb_last = res["gb"][2]
        if ga[2][1][1] == gb_last[1][1]:
            bad.append("the cursor line has the colors of the other line: 'cursorline' is not read %r %r" % (ga[2], gb_last))
ok = not bad
detail = "%s" % (bad or res)
PY
}


# Tab-indented lines: the rows of a tab's cells hold no byte that starts there, and ghost text onto a row of its own.
case_19() {
  local cols
  for cols in 62 50 80; do
    nbgen "rbtabs$cols" "$WORK/rbtabs.ipynb"
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    open_nb rbtabs.ipynb "$cols" 40 "zz1 = 1"
    render_quiet
    lua_cmd 'vim.bo.tabstop = 8 vim.cmd("redraw!")'
    if [ "$cols" = 80 ]; then
      lua_cmd 'local ns = vim.api.nvim_create_namespace("cbx_float") local l = vim.fn.search("^t70 = ", "n") - 1 vim.api.nvim_buf_set_extmark(0, ns, l, #vim.api.nvim_buf_get_lines(0, l, l + 1, false)[1], { virt_text = { { ("H"):rep(10), "Comment" } }, virt_text_pos = "inline" })'
    fi
    rb_capture "$WORK/c19_${cols}_off.txt" "$WORK/c19_${cols}_on.txt"
    rb_compare "tabs and ghost text at $cols columns" "$WORK/c19_${cols}_off.txt" "$WORK/c19_${cols}_on.txt" "$cols" 4
    rb_nwins "$cols-tabs"
    # rows of a tab's cells only hold no byte: a float; the row ghost text ends in holds the line's end: a mark
    check_py "$cols columns: a window of the border exists exactly where a row has no byte to hang a mark on" "$WORK/c19_${cols}_on.txt" <<PY
n = int("$(rb_nwins_is "$cols-tabs")")
ok = (n >= 2) == ("$cols" != "80")
detail = "%d windows" % n
PY
    lua_cmd 'vim.wo.smoothscroll = true vim.cmd("normal! gg") vim.cmd("redraw")'
    local n
    for n in 1 2 3; do
      k C-e
      rb_capture "$WORK/c19_${cols}_off$n.txt" "$WORK/c19_${cols}_on$n.txt"
      rb_compare "tabs and ghost text at $cols columns, a smooth scroll of $n" "$WORK/c19_${cols}_off$n.txt" "$WORK/c19_${cols}_on$n.txt" "$cols" 2
    done
    quit_nb
  done
  # Neovim counts a tab it pads past the next row (7 tabs and a tag at 50 columns) as one row more than is drawn,
  # so a line under it is placed a row low by the API: the float never goes over a cell that holds text
  nbgen rbtabsdrift "$WORK/rbtabs.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbtabs.ipynb 50 60 "zz1 = 1"
  render_quiet
  lua_cmd 'vim.bo.tabstop = 8 vim.cmd("redraw!")'
  rb_capture "$WORK/c19_d_off.txt" "$WORK/c19_d_on.txt"
  check_py "a line whose rows Neovim counts wrong above a float line: no float is over a cell with text" "$WORK/c19_d_on.txt" <<PY
off = open("$WORK/c19_d_off.txt", encoding="utf-8").read().split("\n")
on = open("$WORK/c19_d_on.txt", encoding="utf-8").read().split("\n")
# Neovim may draw the line below the tab lines twice (see rb_compare's "dedup"), in one screen and not in the other
def undup(rows):
    out = []
    for r in rows:
        if out and r[6:49].strip() and r[:49] == out[-1][:49]:
            continue
        out.append(r)
    return out
off, on = undup(off), undup(on)
bad = []
for i, (a, b) in enumerate(zip(off, on)):
    if len(a) >= 50 and len(b) >= 50 and a[49] not in (" ", "│") and a[49] != b[49]:
        bad.append("row %d: %r became %r" % (i + 1, a[49], b[49]))
ok = not bad
detail = "\n".join(bad)
PY
  # and the border itself: the rows of the second line sit under the rows Neovim counts one too many, and each
  # blank last cell of them has its border (the walk's count of the rows above is what is drawn), at the top
  # and with a smooth scroll of one to three rows
  rb_compare "tabs where Neovim counts a row too many, 50 columns" "$WORK/c19_d_off.txt" "$WORK/c19_d_on.txt" 50 4 dedup
  lua_cmd 'vim.wo.smoothscroll = true vim.cmd("normal! gg") vim.cmd("redraw")'
  local n
  for n in 1 2 3; do
    k C-e
    rb_capture "$WORK/c19_d_off$n.txt" "$WORK/c19_d_on$n.txt"
    rb_compare "tabs where Neovim counts a row too many, 50 columns, a smooth scroll of $n" "$WORK/c19_d_off$n.txt" "$WORK/c19_d_on$n.txt" 50 2 dedup
  done
  quit_nb
  # A redraw! (as CellMode's layout and WinEnter handlers make on a split, :only or a return to the window) has the
  # statuscolumn evaluated again, and Neovim reports the bare number width (4) until the first line is drawn: its
  # columns are then for a text width that is not drawn. A
  # line it had not read under that layout must not be given a mark from them: the rows of the tab line here, the
  # '*' of its tag at a row's last cell among them, keep the border where they are blank and the tag where it is.
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbtabs.ipynb 50 20 "zz1 = 1"
  render_quiet
  lua_cmd 'vim.bo.tabstop = 8 vim.cmd("redraw!")'
  local skip
  for skip in 1 2 3; do
    # (the memo forgotten and its warm-up off, so that the lines are unseen when the view changes)
    lua_cmd 'local R = require("jupynvim.notebook.render") R._rborder_warm_on = false R._rborder_forget() vim.wo.smoothscroll = true vim.fn.winrestview({ topline = 2, topfill = 0, skipcol = '"$skip"' * 43, lnum = 3, col = 0 }) vim.cmd("redraw!")'
    rb_capture "$WORK/c19_t_off$skip.txt" "$WORK/c19_t_on$skip.txt"
    rb_compare "tabs, a view change and a redraw! (bare number width), view $skip: no border over the tag" "$WORK/c19_t_off$skip.txt" "$WORK/c19_t_on$skip.txt" 50 2 dedup
  done
  # with every line known to the memo, the floats of the tab rows are placed from the API's counts of rows, which are for
  # the stale width in that redraw: it is followed by another, which places them again
  lua_cmd 'vim.fn.winrestview({ topline = 1, topfill = 1, skipcol = 0, lnum = 3, col = 0 }) vim.cmd("redraw!")'
  sleep 1
  lua_cmd 'vim.api.nvim__redraw({ win = 0, statuscolumn = true, valid = false })'
  sleep 1
  settle_cap "$WORK/c19_t_on5.txt"
  lua_cmd '_G.__rb = require("jupynvim.notebook").get(0) _G.__rbs = _G.__rb._rborder _G.__rb._rborder = {} vim.cmd("redraw!")'
  settle_cap "$WORK/c19_t_off5.txt"
  lua_cmd '_G.__rb._rborder = _G.__rbs vim.cmd("redraw!")'
  rb_compare "tabs, the statuscolumn redrawn with the lines known: the floats are placed again, every blank last cell has its border" "$WORK/c19_t_off5.txt" "$WORK/c19_t_on5.txt" 50 2 dedup
  # and lines it has not seen at all (the memo forgotten) when that redraw comes, which the redraw that follows (it draws
  # the cursor's line only) does not give marks: they are given none then and are drawn again once the width is back, so
  # every row of them has its border or its text
  lua_cmd 'vim.fn.winrestview({ topline = 1, topfill = 1, skipcol = 0, lnum = 2, col = 0 }) vim.cmd("redraw!")'
  sleep 1
  lua_cmd 'local R = require("jupynvim.notebook.render") R._rborder_warm_on = false R._rborder_forget() vim.fn.winrestview({ topline = 2, topfill = 0, skipcol = 0, lnum = 3, col = 0 }) vim.cmd("redraw!")'
  sleep 1
  settle_cap "$WORK/c19_t_on4.txt"
  lua_cmd '_G.__rb = require("jupynvim.notebook").get(0) _G.__rbs = _G.__rb._rborder _G.__rb._rborder = {} vim.cmd("redraw!")'
  settle_cap "$WORK/c19_t_off4.txt"
  lua_cmd '_G.__rb._rborder = _G.__rbs vim.cmd("redraw!")'
  rb_compare "tabs, the statuscolumn redrawn with every line unseen: the lines are drawn again, every blank last cell has its border" "$WORK/c19_t_off4.txt" "$WORK/c19_t_on4.txt" 50 2 dedup
  quit_nb
  # 'cursorlineopt' screenline with the cursor on a tab that runs over a row end (the 7th of 7 at 62 columns): Neovim
  # paints no row of the line then. A float on the row that tab starts on (over right_align text of hl_mode combine that
  # ends in a blank, which shows what is under it) has no CursorLine either; with the cursor on the first tab it has
  nbgen rbtabs62 "$WORK/rbtabs.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbtabs.ipynb 62 30 "zz1 = 1"
  render_quiet
  lua_cmd 'vim.bo.tabstop = 8 vim.api.nvim_set_hl(0, "Normal", { fg = 0xd0d0d0, bg = 0x202020 }) vim.api.nvim_set_hl(0, "CursorLine", { bg = 0x403020 }) vim.api.nvim_set_hl(0, "FloatBorder", { fg = 0x808080 }) vim.api.nvim_buf_set_extmark(0, vim.api.nvim_create_namespace("cbx_float"), 0, 0, { virt_text = { { "R ", "Comment" } }, virt_text_pos = "right_align", hl_mode = "combine" }) vim.cmd("redraw!")'
  k Enter
  lua_cmd 'vim.wo.cursorlineopt = "screenline" vim.fn.cursor(1, 7) vim.cmd("redraw")'
  rb_float_bg "screenline, the cursor on a tab that runs over a row end: the float on the row it starts on has no CursorLine" "R│" 0 202020
  lua_cmd 'vim.fn.cursor(1, 1) vim.cmd("redraw")'
  rb_float_bg "screenline, the cursor on the first tab: the float on its row has CursorLine" "R│" 0 403020
  quit_nb
}

# 'list' on, by hand. rb_list_sets: the settings read in turn, each wrap and nowrap.
case_20() {
  local kind set wrap
  for kind in ascii code; do
    nbgen "rbpage:$kind:80" "$WORK/rbpage.ipynb"
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    open_nb rbpage.ipynb 80 40 "#1 "
    render_quiet
    lua_cmd 'vim.cmd("redraw!")'
    for wrap in wrap nowrap; do
      for set in "DEFAULT" "space:·" "lead:.,trail:-" "multispace:ab" "leadmultispace:cd,tab:> " "tab:>-,trail:·,nbsp:+,eol:¬"; do
        if [ "$set" = DEFAULT ]; then
          lua_cmd 'vim.cmd("setlocal list '"$wrap"' listchars&")'
        else
          lua_cmd 'vim.cmd("setlocal list '"$wrap"'") vim.wo.listchars = "'"$set"'"'
        fi
        rb_capture "$WORK/c20_off.txt" "$WORK/c20_on.txt"
        rb_compare "'list' $set, $wrap, $kind page" "$WORK/c20_off.txt" "$WORK/c20_on.txt" 80 8
        lua_cmd 'vim.cmd("normal! 10" .. vim.keycode("<C-e>")) vim.cmd("redraw")'
        rb_capture "$WORK/c20_off.txt" "$WORK/c20_on.txt"
        rb_compare "'list' $set, $wrap, $kind page, scrolled" "$WORK/c20_off.txt" "$WORK/c20_on.txt" 80 8
        lua_cmd 'vim.cmd("normal! gg") vim.cmd("redraw")'
      done
    done
    quit_nb
  done
}

# The last cell beside other virtual text.
case_21() {
  nbgen rbmix "$WORK/rbmix.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbmix.ipynb 80 40 "z = 1"
  render_quiet
  # real diagnostics, spacing as a usual setup has it, and indent guides: an overlay per indent, as snacks indent draws
  lua_cmd 'vim.diagnostic.config({ virtual_text = { spacing = 4 }, signs = false, underline = false })'
  lua_cmd 'local d = {} for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do if l:match("^        d%d%d = ") then d[#d + 1] = { lnum = i - 1, col = 0, message = "Import or name could not be resolved", severity = vim.diagnostic.severity.ERROR } end end vim.diagnostic.set(vim.api.nvim_create_namespace("cbx_diag"), 0, d)'
  lua_cmd '_G.__guides = function() local ns = vim.api.nvim_create_namespace("cbx_guides") vim.api.nvim_buf_clear_namespace(0, ns, 0, -1) for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do if l:match("^        ") then for c = 0, 4, 4 do vim.api.nvim_buf_set_extmark(0, ns, i - 1, 0, { virt_text = { { "\u{2502}", "NonText" } }, virt_text_pos = "overlay", virt_text_win_col = c, virt_text_repeat_linebreak = true, hl_mode = "combine", priority = 1 }) end end end end'
  lua_cmd '__guides()'
  rb_capture "$WORK/c21_off.txt" "$WORK/c21_on.txt"
  rb_compare "a diagnostic beside indent guides" "$WORK/c21_off.txt" "$WORK/c21_on.txt" 80 14
  lua_cmd 'vim.diagnostic.reset()'
  # a right_align text of another namespace: a letter at the edge on odd lines, a blank on even ones
  lua_cmd 'local ns = vim.api.nvim_create_namespace("cbx_ra") for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do if l:match("^        d%d%d = ") then vim.api.nvim_buf_set_extmark(0, ns, i - 1, 0, { virt_text = { { i % 2 == 0 and "ab " or "abc", "Comment" } }, virt_text_pos = "right_align" }) end end'
  rb_capture "$WORK/c21_off.txt" "$WORK/c21_on.txt"
  rb_compare "right_align text of another namespace, a letter or a blank at the edge" "$WORK/c21_off.txt" "$WORK/c21_on.txt" 80 14
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_ra"), 0, -1) local ns = vim.api.nvim_create_namespace("cbx_era") for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do if l:match("^        d%d%d = ") then vim.api.nvim_buf_set_extmark(0, ns, i - 1, 0, { virt_text = { { i % 2 == 0 and "end of it " or "end of it", "Comment" } }, virt_text_pos = "eol_right_align" }) end end'
  rb_capture "$WORK/c21_off.txt" "$WORK/c21_on.txt"
  rb_compare "eol_right_align text" "$WORK/c21_off.txt" "$WORK/c21_on.txt" 80 14
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_era"), 0, -1) local ns = vim.api.nvim_create_namespace("cbx_tab") for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do if l:match("^        d%d%d = ") then vim.api.nvim_buf_set_extmark(0, ns, i - 1, 0, { virt_text = { { " a\tb c", "Comment" } }, virt_text_pos = "eol" }) end end'
  rb_capture "$WORK/c21_off.txt" "$WORK/c21_on.txt"
  rb_compare "end-of-line text ' a<tab>b c' (a tab in it)" "$WORK/c21_off.txt" "$WORK/c21_on.txt" 80 14
  lua_cmd 'vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("cbx_tab"), 0, -1) vim.o.breakat = " " local ns = vim.api.nvim_create_namespace("cbx_g") local l = vim.fn.search("^t70 = ", "n") - 1 for _, n in ipairs({ 10, 40, 85 }) do vim.api.nvim_buf_set_extmark(0, ns, l, #vim.api.nvim_buf_get_lines(0, l, l + 1, false)[1], { virt_text = { { ("g"):rep(n), "Comment" } }, virt_text_pos = "inline" }) end'
  rb_capture "$WORK/c21_off.txt" "$WORK/c21_on.txt"
  rb_compare "'breakat' a blank alone, ghost text at the end of a 70 cell line" "$WORK/c21_off.txt" "$WORK/c21_on.txt" 80 4
  quit_nb
}


# rb_bytes FILE: the bytes the terminal was sent so far, from the typescript of `script`
rb_bytes() { python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$1"; }
# rb_script_nb NB COLS ROWS MARK: open_nb under script(1), which records every byte nvim writes to its terminal.
# The typescript is flushed on every write (-F on macOS, -f elsewhere): without it script writes the file in blocks
# of 4 KiB (on macOS also every 30 s), so its size, which rb_bytes reads, is a multiple of 4 KiB that lags what nvim
# wrote, and a count of a few KiB moves by a block with what came before it.
# The two scripts take the command differently: the BSD one of macOS as the words after the file, util-linux's (Linux)
# as one string given to -c, since it reads a word after the file that starts with - as an option of its own (`nvim -u`
# ends it with "invalid option -- 'u'" before nvim starts, and the keys meant for nvim go to the pane's shell).
rb_script_nb() {
  local run="script -q -f -c 'nvim -u $WORK/init.lua $1' $WORK/typescript"
  [ "$(uname -s)" = Darwin ] && run="script -q -F $WORK/typescript nvim -u $WORK/init.lua $1"
  stop_session
  tmux new-session -d -s "$S" -x "$2" -y "$3"
  tmux set-option -t "=$S:" status off
  rm -f "$WORK/typescript"
  tmux send-keys -t "=$S:" "cd $WORK && XDG_STATE_HOME=$WORK/state $run" Enter
  local n=0
  until cap | grep -qF -- "$4"; do
    n=$((n + 1))
    if [ "$n" -gt 100 ]; then fail_later "open $1 under script: '$4' never showed within 20 s"; return 1; fi
    sleep 0.2
  done
  nv_sync
}

# The floats' life, and what they cost.
# rb_frame_check: a page of rows that end in Z around rows with a float, scrolled up and down under the recorder
# (tests/lib/vkitty/relay.py) and replayed by tests/lib/cells/float_frames.py, a frame being the screen where Neovim
# ends an update. The terminals this plugin supports answer Neovim's query for synchronized output, and Neovim then
# puts every update between CSI ? 2026 h and CSI ? 2026 l, which is what such a terminal shows as one frame; tmux does
# not answer, so the test gives the answer (CSI ? 2026 ; 2 $ y: the mode is known, and off) once nvim is up.
# The reader's own test (S1 to S6: one update in pieces, two in one piece, none, bytes between updates, a resize, another
# channel) is the first check. The keys are typed one at a time, each once nvim has taken the one before it (nvim ends the
# update of a key before it reads the next), and after each key nvim says which rows of line ids it drew (screenpos): each
# of those screens must be a frame of the recording, and each key must have moved the page, so what the check reads does not
# depend on how many updates a loaded host folds into one.
rb_frame_check() {
  local i
  nbgen rbzpage "$WORK/rbzpage.ipynb"
  rm -rf "$WORK/state" "$WORK/rec_frames"; rm -f "$WORK/rec"
  stop_session
  tmux new-session -d -s "$S" -x 80 -y 30
  tmux set-option -t "=$S:" status off
  tmux send-keys -t "=$S:" "cd $WORK && XDG_STATE_HOME=$WORK/state python3 -I $ROOT/tests/lib/vkitty/relay.py --rec $WORK/rec_frames --size 80x30 --hop none -- nvim -u $WORK/init.lua rbzpage.ipynb" Enter
  i=0
  until cap | grep -qF -- "r001 = "; do
    i=$((i + 1))
    if [ "$i" -gt 150 ]; then fail_later "open rbzpage.ipynb under the recorder: never showed within 30 s"; break; fi
    sleep 0.2
  done
  nv_sync
  tmux send-keys -t "=$S:" -H 1b 5b 3f 32 30 32 36 3b 32 24 79
  nv_sync
  render_quiet
  rb_float_lua
  lua_cmd 'for n = 1, 10 do __g(string.format("g%02d", n), n % 2) end'
  lua_cmd '_G.__zview = function() local w, t = vim.api.nvim_get_current_win(), {} for l = vim.fn.line("w0"), vim.fn.line("w$") do local id = (vim.api.nvim_buf_get_lines(0, l - 1, l, false)[1] or ""):match("^(r%d%d%d) = ") local p = id and vim.fn.screenpos(w, l, 1) if p and p.row > 0 then t[#t + 1] = p.row .. ":" .. id end end return table.concat(t, " ") end'
  sleep 1
  lua_cmd '__rec("zv 0 " .. __zview())'
  for i in $(seq 1 24); do
    if [ "$i" -le 12 ]; then tmux send-keys -t "=$S:" C-e; else tmux send-keys -t "=$S:" C-y; fi
    lua_cmd '__rec("zv '"$i"' " .. __zview())'
  done
  sleep 1
  rb_nwins zframes
  k Escape; k ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15 s of :qa!"
  i=0
  until [ -e "$WORK/rec_frames/done" ]; do
    i=$((i + 1))
    if [ "$i" -gt 100 ]; then fail_later "the recording never ended"; break; fi
    sleep 0.2
  done
  python3 -I "$ROOT/tests/lib/cells/float_frames.py" --selftest > "$WORK/selftest.txt" 2>&1
  rm -f "$WORK/views.txt"
  python3 -I "$ROOT/tests/lib/cells/float_frames.py" "$WORK/rec_frames" 73 --views "$WORK/views.txt" > "$WORK/frames.txt" 2>&1
  [ -n "${JNV_KEEP_FRAMES:-}" ] && cp -R "$WORK/rec_frames" "$JNV_KEEP_FRAMES"
  head -1 "$WORK/frames.txt" | sed 's/^/  frame check: /'
  check_py "the frame reader's own test: a frame is read where an update ends (one update in pieces, two in one piece, none, bytes between updates, a resize, another channel)" "$WORK/selftest.txt" <<PY
ok = text.strip() == "selftest ok 6"
detail = text
PY
  # a recording in which no update ends (the stream of a terminal that was never told it synchronizes) reads as none
  rm -rf "$WORK/rec_none"
  python3 -I - "$WORK" "$ROOT" > "$WORK/frames_none.txt" 2>&1 <<PY
import os, subprocess, sys
work, root = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(root, "tests", "lib"))
from vkitty.recording import RecordingWriter
path = os.path.join(work, "rec_none")
w = RecordingWriter(path, {"cols": 80, "rows": 6, "cell": [13, 33], "pad": 4, "hop": "none"})
w.data("tui", b"\x1b[1;1H       r001 = xxxxxxxx", 0.01)
w.close(0)
r = subprocess.run([sys.executable, "-I", os.path.join(root, "tests", "lib", "cells", "float_frames.py"), path, "73"], capture_output=True, text=True)
print(r.returncode, r.stdout.strip().replace("\n", " | "))
PY
  check_py "a recording in which no update ends: the reader exits 1 and says there was no synchronized update" "$WORK/frames_none.txt" <<PY
ok = text.startswith("1 ") and "no synchronized update in the recording" in text
detail = text
PY
  check_py "every frame of a scroll past rows with a float: a row of the page that ends in Z never shows the border instead (the screen after each of the 24 keys is a frame, each key moved the page)" "$WORK/frames.txt" <<PY
text = open("$WORK/frames.txt").read()
import os, re
m = re.match(r"frames (\d+) rows (\d+) bad (\d+)", text)
floats = int("$(rb_nwins_is zframes)")
zv = {}
for l in open("$WORK/rec").read().split("\n"):
    if l.startswith("zv "):
        k, _, v = l[3:].partition(" ")
        zv[int(k)] = v
views = set(open("$WORK/views.txt", encoding="utf-8").read().split("\n")) if os.path.exists("$WORK/views.txt") else set()
keys = [zv.get(i, "") for i in range(25)]
moved = sum(1 for i in range(24) if keys[i] and keys[i + 1] and keys[i + 1] != keys[i])
missing = [i for i in range(25) if not keys[i] or keys[i] not in views]
ok = bool(m) and int(m.group(3)) == 0 and moved == 24 and not missing and floats >= 2
detail = text + "\nkeys that moved the page %d of 24; screens (0 before the first key) not among the frames %r; windows at the end %d" % (moved, missing, floats)
if missing:
    detail += "\nfirst missing screen %r" % keys[missing[0]]
PY
}

case_24() {
  local b0 b1 b2 off on i
  # a diagnostic for runs under load, which the suite never sets: only the frame check, JNV_C24_FRAMES times
  if [ -n "${JNV_C24_FRAMES:-}" ]; then
    for i in $(seq 1 "$JNV_C24_FRAMES"); do rb_frame_check; done
    return
  fi
  nbgen rbfloatlong "$WORK/rbfloat.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbfloat.ipynb 80 30 "zz1 = 1"
  render_quiet
  rb_nwins before
  lua_cmd '_G.__c24buf = vim.api.nvim_get_current_buf() vim.wo.smoothscroll = true'
  rb_float_lua
  lua_cmd '__g("ga80", 0) __g("gb80", 1)'
  settle_cap "$WORK/c24_a.txt"
  rb_nwins with
  check_py "no window of the border while no row needs one, and ghost text over two row ends brings it" "$WORK/c24_a.txt" <<PY
n0, n1 = int("$(rb_nwins_is before)"), int("$(rb_nwins_is with)")
ok = n0 == 1 and 2 <= n1 <= 3
detail = "windows before %d, with the ghost text %d" % (n0, n1)
PY
  # a float on the screen stays for as long as it is shown, however long nothing redraws
  rb_float_stays "ga80 = " 80
  # a scroll moves it with its row
  for i in 1 2 3; do k C-e; done
  rb_capture "$WORK/c24_off.txt" "$WORK/c24_on.txt"
  rb_compare "the float moves with its row on a scroll of three rows" "$WORK/c24_off.txt" "$WORK/c24_on.txt" 80 4
  # lines inserted above it: Neovim moves the rows below without drawing them again, and the float goes with its line
  lua_cmd 'vim.cmd("normal! gg") vim.cmd("redraw!")'
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") local w = vim.api.nvim_get_current_win() local function keys() local t = {} for r in pairs(BF._state(w).anchors) do t[#t + 1] = r end table.sort(t) return table.concat(t, ",") end local before = keys() vim.bo.modifiable = true vim.api.nvim_buf_set_lines(0, 0, 0, false, { "ins1 = 1", "ins2 = 2" }) __rec("anchors " .. before .. " " .. keys()) vim.cmd("redraw")'
  check_py "the buffer's on_lines moves the float rows of the lines below a change with them, at once" "$WORK/c24_a.txt" <<PY
line = [l for l in open("$WORK/rec").read().split("\n") if l.startswith("anchors ")][-1]
before, after = [[int(x) for x in part.split(",") if x] for part in (line[8:].split(" ") + ["", ""])[:2]]
ok = len(before) >= 1 and after == [x + 2 for x in before]
detail = line
PY
  rb_capture "$WORK/c24_off1.txt" "$WORK/c24_on1.txt"
  rb_compare "two lines inserted above: the float is on its line's row" "$WORK/c24_off1.txt" "$WORK/c24_on1.txt" 80 4
  lua_cmd 'vim.api.nvim_buf_set_lines(0, 0, 2, false, {}) vim.bo.modifiable = false vim.cmd("redraw")'
  rb_capture "$WORK/c24_off1.txt" "$WORK/c24_on1.txt"
  rb_compare "and removed again" "$WORK/c24_off1.txt" "$WORK/c24_on1.txt" 80 4
  # what takes the floats' windows away or the screen from nvim, with the line in view: the border is back, or never left
  # (a float shown is in use however long it is, a window that is gone is made again by the redraw that needs it)
  lua_cmd 'vim.cmd("fclose!")'
  rb_float_kept ":fclose!: the floats closed by hand, the row under its line ends in the border again"
  lua_cmd 'vim.cmd("only")'
  rb_float_kept ":only in the notebook window: the row under its line ends in the border"
  lua_cmd 'vim.cmd("tabnew")'
  sleep 4
  rb_nwins tabaway
  lua_cmd 'vim.cmd("tabclose") local st = require("jupynvim.notebook.rborder_float")._state(vim.api.nvim_get_current_win()) __rec("tabback " .. (st and #st.pool or 0))'
  rb_float_kept "a tab away for 4 s and back: the row under its line ends in the border"
  # nothing of a window in another tab page is on the screen, and Neovim 0.11.5 crashes when nvim_win_close closes the last
  # window of another tab page that holds a float: its floats go when its tab page is left, and come back before its redraw
  check_py "a tab away: the notebook window's floats are closed while its tab page is not shown, and made again as it comes back, before its redraw" "$WORK/c24_a.txt" <<PY
rec = open("$WORK/rec").read().split("\n")
away = int("$(rb_nwins_is tabaway)")
back = [l for l in rec if l.startswith("tabback ")][-1].split()[1]
ok = away == 2 and int(back) >= 1
detail = "windows while away %d (the notebook's and the new tab page's), floats as the tab page came back %s" % (away, back)
PY
  tmux send-keys -t "=$S:" C-z
  sleep 4
  tmux send-keys -t "=$S:" -l "fg"
  tmux send-keys -t "=$S:" Enter
  wait_screen "any('ga80 = ' in l for l in lines)" 20 || fail_later "nvim did not come back to the screen within 20 s of fg"
  nv_sync
  rb_float_kept "nvim suspended for 4 s (CTRL-Z, fg): the row under its line ends in the border"
  # the line leaves the view: the floats are hidden at once, closed two seconds later
  lua_cmd 'vim.cmd("normal! G") vim.cmd("redraw!")'
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") local st = BF._state(vim.api.nvim_get_current_win()) local n = 0 for _, f in ipairs(st and st.pool or {}) do if f.shown then n = n + 1 end end __rec("shown " .. n .. " pool " .. (st and #st.pool or 0))'
  settle_cap "$WORK/c24_b.txt"
  check_py "the line leaves the view: its floats are hidden, not shown" "$WORK/c24_b.txt" <<PY
rec = open("$WORK/rec").read().split("\n")
r = [l for l in rec if l.startswith("shown ")][-1]
ok = r.startswith("shown 0 ")
detail = r
PY
  rb_nwins_until late 1 20
  check_py "and closed two to three seconds after (a wait of 20 s at most)" "$WORK/c24_b.txt" <<PY
n = int("$(rb_nwins_is late)")
ok = n == 1
detail = "%d windows" % n
PY
  # back: the float is made again
  lua_cmd 'vim.cmd("normal! gg") vim.cmd("redraw!")'
  sleep 1
  rb_nwins back
  check_py "back at the line: a float again" "$WORK/c24_b.txt" <<PY
n = int("$(rb_nwins_is back)")
ok = n >= 2
detail = "%d windows" % n
PY
  # the notebook window goes to another buffer (:enew, and :bnext to it once the notebook is back): no float is shown
  # over it, none is left on the screen
  local how
  for how in enew bnext; do
    if [ "$how" = enew ]; then
      lua_cmd 'vim.cmd("enew") vim.cmd("redraw")'
    else
      lua_cmd 'vim.cmd("buffer #") vim.cmd("normal! gg") vim.cmd("redraw!")'
      sleep 1
      rb_float_shown "$how-nb"
      lua_cmd 'vim.cmd("bnext") vim.cmd("redraw")'
    fi
    rb_float_shown "$how"
    settle_cap "$WORK/c24_$how.txt"
    check_py ":$how from the notebook window: no float of the border is shown, none is on the screen" "$WORK/c24_$how.txt" <<PY
rec = open("$WORK/rec").read().split("\n")
def shown(tag): return [l for l in rec if l.startswith("fshown %s " % tag)][-1].split()[2]
before = shown("$how-nb") if "$how" == "bnext" else "1"
after = shown("$how")
bars = [l for l in lines if l.rstrip().endswith("│")]
ok = int(before) >= 1 and after == "0" and not bars
detail = "floats shown before %s, after %s; rows ending in the border %r" % (before, after, bars[:3])
PY
    if [ "$how" = enew ]; then
      # the window that shows another buffer hid its floats (idle): they are closed two to three seconds after
      rb_nwins_until enewlate 1 20
      check_py ":enew: the floats the window hid are closed two to three seconds later (a wait of 20 s at most)" "$WORK/c24_$how.txt" <<PY
n = int("$(rb_nwins_is enewlate)")
ok = n == 1
detail = "%d windows" % n
PY
    fi
  done
  lua_cmd 'vim.cmd("buffer #") vim.cmd("normal! gg") vim.cmd("redraw!")'
  sleep 1
  # the notebook window closed (:new, :only): nothing is left
  lua_cmd 'vim.cmd("new") vim.cmd("only")'
  sleep 1
  rb_nwins gone
  check_py ":only from another window closes the notebook window and with it every float" "$WORK/c24_b.txt" <<PY
n = int("$(rb_nwins_is gone)")
ok = n == 1
detail = "%d windows" % n
PY
  # the notebook window goes with no WinClosed while a float is shown: closed under :noautocmd, or from inside another
  # autocommand's callback that is not nested (a plugin's handler that closes windows); the redraw the close brings drops
  # its floats (no timer runs while one is shown), none is left on the screen over the window that takes its rows
  lua_cmd '_G.__c24wc = 0 vim.api.nvim_create_autocmd("WinClosed", { callback = function() _G.__c24wc = _G.__c24wc + 1 end }) vim.api.nvim_create_autocmd("User", { pattern = "C24Close", callback = function() vim.api.nvim_win_close(_G.__c24nb, true) end })'
  for how in noautocmd autocmd; do
    lua_cmd 'vim.cmd("buffer " .. _G.__c24buf) vim.cmd("normal! gg") _G.__c24nb = vim.api.nvim_get_current_win() vim.cmd("aboveleft 5new") vim.cmd("wincmd p") vim.cmd("redraw!")'
    wait_screen "(lambda h: len(h) == 1 and len(lines) > h[0] + 1 and lines[h[0] + 1][79:80] == '│')([i for i, l in enumerate(lines) if 'ga80 = ' in l])" 10
    rb_float_shown "$how-nb"
    # the timer the floats' making started is gone first (it stops itself once a float is shown): only what the close
    # brings can drop the window
    lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") vim.wait(20000, function() return not BF._timer_on() end, 20) __rec("c24timer '"$how"' " .. tostring(BF._timer_on())) _G.__c24wc = 0'
    if [ "$how" = noautocmd ]; then
      lua_cmd 'vim.cmd("noautocmd close!")'
    else
      lua_cmd 'vim.cmd("doautocmd User C24Close")'
    fi
    rb_nwins_until "$how-gone" 1 10
    settle_cap "$WORK/c24_$how.txt"
    lua_cmd '__rec("winclosed '"$how"' " .. _G.__c24wc .. " " .. tostring(vim.api.nvim_win_is_valid(_G.__c24nb)))'
    check_py "the notebook window closed $([ "$how" = noautocmd ] && echo "with :noautocmd close!" || echo "from an autocommand callback that is not nested") (no WinClosed) while a float is shown: its floats are closed, none is left on the screen" "$WORK/c24_$how.txt" <<PY
rec = open("$WORK/rec").read().split("\n")
before = [l for l in rec if l.startswith("fshown $how-nb ")][-1].split()[2]
timer = [l for l in rec if l.startswith("c24timer $how ")][-1].split()[2]
wc = [l for l in rec if l.startswith("winclosed $how ")][-1].split()[2:]
n = int("$(rb_nwins_is "$how-gone")")
bars = [l for l in lines if l.rstrip().endswith("│")]
ok = int(before) >= 1 and timer == "false" and wc == ["0", "false"] and n == 1 and not bars
detail = "floats shown before %s, timer at the close %s; WinClosed fired, window valid: %r; windows after %d; rows ending in the border %r" % (before, timer, wc, n, bars[:3])
PY
  done
  quit_nb

  # the bytes a scroll sends: a page that needs no float sends no more with the floats on than off
  nbgen "rbpage:ascii:80" "$WORK/rbpage.ipynb"
  for mode in off on; do
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    rb_script_nb rbpage.ipynb 80 40 "#1 "
    render_quiet
    [ "$mode" = off ] && lua_cmd 'require("jupynvim.notebook.rborder_float")._enabled = false'
    sleep 1
    b0="$(rb_bytes "$WORK/typescript")"
    for i in $(seq 1 20); do tmux send-keys -t "=$S:" C-e; sleep 0.1; done
    sleep 1
    b1="$(rb_bytes "$WORK/typescript")"
    eval "bytes_$mode=$((b1 - b0))"
    k Escape; k ":qa!" Enter
    jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15 s of :qa!"
  done
  echo "  20 scrolls of a page that needs no float: $bytes_off bytes with the floats off, $bytes_on on"
  check_py "20 scrolls of a page that needs no float send no more bytes with the floats on (+5%) than off" "$WORK/c24_b.txt" <<PY
off, on = $bytes_off, $bytes_on
ok = off > 1000 and on <= off * 1.05
detail = "off %d bytes, on %d" % (off, on)
PY

  rb_frame_check

  # the cost: 16 float rows in view, 20 redraws
  nbgen rbtabsmany "$WORK/rbtabsmany.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb rbtabsmany.ipynb 62 40 "zz1 = 1"
  render_quiet
  lua_cmd 'vim.bo.tabstop = 8 vim.cmd("redraw!")'
  sleep 1
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") local PC = dofile("'"$ROOT"'/tests/lib/cells/perfclock.lua") local m = PC.meter() local b, f = BF.begin, BF.finish BF.begin, BF.finish = m.wrap(b), m.wrap(f) local s = {} for i = 1, 40 do m.reset() vim.cmd("redraw!") s[i] = m.take() end BF.begin, BF.finish = b, f local v = PC.verdict(s, 50 * PC.us, 0.5, "cpu") __rec("cost1 " .. v.state .. " " .. #s .. " " .. PC.report("B11 floats", v, s, 50 * PC.us, "us"))'
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") local st = BF._state(vim.api.nvim_get_current_win()) local n = 0 for _, f in ipairs(st and st.pool or {}) do if f.shown then n = n + 1 end end __rec("shown " .. n)'
  settle_cap "$WORK/c24_c.txt"
  grep '^cost1 ' "$WORK/rec" | tail -1 | sed 's/^/  /'
  check_py "16 rows of tab cells in view (eight lines, several floats): the floats' code takes under 50 us CPU a full redraw (median of 40, perfclock)" "$WORK/c24_c.txt" <<PY
rec = open("$WORK/rec").read().split("\n")
cost = [l for l in rec if l.startswith("cost1 ")][-1].split(None, 3)
shown = int([l for l in rec if l.startswith("shown ")][-1].split()[1])
ok = int(cost[2]) >= 20 and shown >= 3 and cost[1] != "FAIL"
detail = "%s, %d floats shown" % (" ".join(cost), shown)
PY
  # and while the view scrolls (every float moves each time), for the record
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") BF._time = true BF._cpu, BF._calls = 0, 0'
  for i in 1 2 3 4 5 6; do tmux send-keys -t "=$S:" C-e; sleep 0.15; tmux send-keys -t "=$S:" C-y; sleep 0.15; done
  sleep 1
  lua_cmd 'local BF = require("jupynvim.notebook.rborder_float") __rec("cost2 " .. BF._cpu .. " " .. BF._calls)'
  grep '^cost2 ' "$WORK/rec" | tail -1 | awk '{ printf "  (scrolling: %.1f us a redraw over %d redraws)\n", $2 / ($3 > 0 ? $3 : 1) * 1e6, $3 }'
  quit_nb
}

# rb_cold TAG [mark]: up to three cold draws of the page the current window shows (the memo forgotten, the page
# drawn, what follows is the event loop's: the border's pending lines and the redraws that complete them), or
# with `mark` one that the caller makes (a resize, say) after this call: then the caller ends with rb_cold_end.
# Per redraw of the window the border's share, both providers whole, CPU time and wall time (the median under
# 4 ms, none over 6 ms of wall), and the completion (D21): in every try at most 3 redraws, one of them asked by the
# border, which draws at most the lines the first one left queued and one more and walks none, and the best of the
# tries that needed a completion within 300 ms of the end of its first redraw (a liveness bound, perfclock.lua's
# PC.tries). Then the rows against the screen with no border (rb_compare).
rb_cold() {
  local tag="$1" try
  lua_cmd '__rbred_start()'
  for try in 1 2 3; do
    lua_cmd '__rbred_try()'
    sleep 1
  done
  rb_cold_end "$tag"
}
rb_cold_end() {
  local tag="$1"
  nv_sync
  sleep 0.5
  lua_cmd "__rbred_stop({{'cpu',0.5,4},{'wall',0.5,4},{'wall',1.0,6}})"
  # this page's own lines: a redraws and a tryspan line for each of its K tries ("in K tries" of its rcv line), then the rcv line
  grep '^redraws \|^tryspan \|^rcv ' "$WORK/rec" | awk '{ l[NR] = $0 } END { k = 1; if (match(l[NR], /in [0-9]+ tries/)) k = 2 * substr(l[NR], RSTART + 3, RLENGTH - 9) + 1
    for (i = NR - k + 1; i <= NR; i++) if (i >= 1) print l[i] }' | sed "s/^/  $tag: /"
  check_py "$tag: each try says whether its callbacks and its redraw cycles ran undisturbed (D14b), and the CPU time of its span" "$WORK/rec" <<PY
c = [l.split() for l in lines if l.startswith("redraws ")]
# redraws N ms X try T clean C cycles K, and beside each try the CPU time of its span (tryspan T wall X cpu Y ...)
s = [l.split() for l in lines if l.startswith("tryspan ")]
ok = len(c) >= 1 and all(len(r) == 10 and r[6] == "clean" and r[8] == "cycles" and r[7] in "01" and r[9] in "01" for r in c) \
    and len(s) == len(c) and all(len(r) >= 6 and r[2] == "wall" and r[4] == "cpu" for r in s)
detail = "\n".join(" ".join(r) for r in c + s)
PY
  rb_verdicts "$tag" "the border's share of every redraw: the median under 4 ms of CPU and of wall time, none over 6 ms of wall time" rvv
  check_py "$tag: the border is complete within 3 redraws, by one redraw of the lines the first one left, and within 300 ms" "$WORK/rec" <<PY
import re
c = [l for l in lines if l.startswith("rcv ")]
# rcv STATE completion: best T ms in K tries (BASIS), redraws N asked A drawn D of Q walks W
m = re.match(r"rcv (\S+) completion: best (\S+) ms in (\d+) tries \((\w+)\), redraws (\d+) asked (\d+) drawn (\d+) of (\d+) walks (\d+)$", c[-1]) if c else None
ok = m is not None and m.group(1) != "FAIL" and int(m.group(3)) >= 1 and int(m.group(5)) <= 3 and int(m.group(6)) <= 1 \
    and int(m.group(7)) <= int(m.group(8)) + 1 and int(m.group(9)) == 0
detail = "\n".join(c) or "no completion line recorded"
PY
}

# Cold pages of six scripts (English, Chinese, Thai, Hindi, Arabic, tab separated Chinese) at 240x70 and 380x100: the
# right border's work in a redraw has a budget (D12), so a page that was never walked is drawn in a few redraws
# with the work spread over them: after the open (warm-up on and off), after a one-column resize, with two inline
# hints on every line.
# the rows against the screen with no border, as case 14 reads them: not Thai and Hindi, where tmux counts the cells of a
# vowel sign its own way; Chinese with the filler of a double-width character that does not fit
rb_cold_compare() {
  local kind="$1" tag="$2" cols="$3" filler=""
  case "$kind" in th|hi) return 0 ;; cjk) filler=filler ;; esac
  rb_capture "$WORK/c23_off.txt" "$WORK/c23_on.txt"
  rb_compare "$tag" "$WORK/c23_off.txt" "$WORK/c23_on.txt" "$cols" 8 "" "$filler"
}
rb_cold_page() {
  local kind="$1" cols="$2" rows="$3" tag
  tag="$kind at ${cols}x${rows}"
  nbgen "rbpage:$kind:$cols" "$WORK/rbtype.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  # Thai and Hindi: the mark is read off nvim's own screen (see open_nb)
  local how=""
  case "$kind" in th|hi) how=grid ;; esac
  open_nb rbtype.ipynb "$cols" "$rows" "#1 " "$how"
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/rbkeys.lua')"
  lua_cmd 'local R = require("jupynvim.notebook.render") vim.wait(10000, function() return not R._rborder_warming() end, 5)'
  rb_cold "$tag, after the open (warm-up on)"
  rb_cold_compare "$kind" "$tag, after the open" "$cols"
  lua_cmd 'require("jupynvim.notebook.render")._rborder_warm_on = false'
  rb_cold "$tag, warm-up off"
  # a one-column resize: the layout is another one, nothing of the memo is its
  lua_cmd '__rbred_start() __rbred_mark()'
  tmux resize-window -t "=$S:" -x $((cols - 1)) -y "$rows"
  sleep 1
  rb_cold_end "$tag, after a one-column resize"
  rb_cold_compare "$kind" "$tag, after the resize" $((cols - 1))
  # two inline hints on every line
  lua_cmd '__rbmarks(1, "inline", true)'
  rb_cold "$tag, with two inline hints on every line"
  rb_cold_compare "$kind" "$tag, with hints" $((cols - 1))
  quit_nb
}
case_23() {
  rb_keys_lua
  local kind
  for kind in ${C23_KINDS:-ascii cjk th hi ar tsvcjk}; do
    [ -n "${C23_SIZES:-}" ] && [[ " $C23_SIZES " != *" 240 "* ]] || rb_cold_page "$kind" 240 70
    rb_cold_page "$kind" 380 100
  done
}

# rb_conceal_lua writes the script of case 22: the conceal sources, set on the notebook in the window, and a
# switch of the border for the screen read in insert mode (a mapping: the command line is no place for it there)
rb_conceal_lua() {
  cat > "$WORK/rbconceal.lua" <<'LUA'
local Q = '((identifier) @x (#eq? @x "lambda") (#set! conceal "\u{3bb}")) (identifier) @variable'
function _G.__c22_setup(lang)
  vim.wo.conceallevel = 2
  if lang == "py" then
    -- a window match, a syntax item and extmarks, each its own conceal
    vim.fn.matchadd("Conceal", "lambda", 10, -1, { conceal = "\u{3bb}" })
    vim.cmd("syntax enable")
    vim.bo.syntax = "python"
    vim.cmd("syntax match Cb22 /!=/ conceal cchar=\u{2260}")
    local ns = vim.api.nvim_create_namespace("cbx22")
    for r, t in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      local from = 1
      while true do
        local c = t:find("None", from, true)
        if not c then break end
        vim.api.nvim_buf_set_extmark(0, ns, r - 1, c - 1, { end_row = r - 1, end_col = c + 3, conceal = "\u{2205}" })
        from = c + 4
      end
    end
  else
    -- the bundled lua parser with a conceal query on every line
    vim.treesitter.query.set("lua", "highlights", Q)
    pcall(vim.treesitter.stop, 0)
    vim.treesitter.start(0, "lua")
  end
  vim.keymap.set("i", "<F5>", function() __c22_flip(true) end, { buffer = 0 })
  vim.keymap.set("i", "<F6>", function() __c22_flip(false) end, { buffer = 0 })
  vim.cmd("redraw!")
end
function _G.__c22_flip(off)
  local nb = require("jupynvim.notebook").get(0)
  if off then
    _G.__c22_kept = _G.__c22_kept or nb._rborder
    nb._rborder = {}
  elseif _G.__c22_kept then
    nb._rborder = _G.__c22_kept
  end
  vim.cmd("redraw!")
end
LUA
}

# (C22_SWEEP=1 with C22_LINES, C22_SEED and C22_PAGES: the same sources on a longer random notebook, every page of
# it read against the screen with no border, instead of the typing and cold page checks)
# Conceal: text a window match, a syntax item, an extmark or a treesitter query hides only empties cells at a
# row's end, so a row that was full ends in a blank, and the border goes there. A python notebook with
# `lambda`, `!=` and `None` hidden (a match, a syntax item, extmarks) and a lua notebook (language_info lua,
# the bundled parser, a query that hides each `lambda`), lines wrapping at 60 and 80 columns, read against
# the same screen with the border off (conceal on in both); with the cursor on a hidden line, Enter and then
# insert mode show the text: its row follows. In the lua notebook, where every line has a hidden token: the
# border's work per key within its limit (B13, D20: instructions and the border's own garbage), both providers under
# the proposal's 1 ms of a keystroke (p95, CPU time and wall time), and a cold page as case 23 reads it.
case_22() {
  rb_conceal_lua
  rb_keys_lua
  local lang cols tag spec
  for spec in "py 60" "py 80" "lua 60" "lua 80"; do
    set -- $spec
    lang="$1"; cols="$2"
    tag="$lang notebook at $cols columns"
    nbgen "conceal:$lang:$cols:${C22_LINES:-60}:${C22_SEED:-3}" "$WORK/rbconceal.ipynb"
    rm -rf "$WORK/state"; rm -f "$WORK/rec"
    open_nb rbconceal.ipynb "$cols" 50 "#1 "
    render_quiet
    lua_cmd "vim.cmd('luafile $WORK/rbconceal.lua')"
    lua_cmd "__c22_setup('$lang')"
    sleep 1
    settle_cap "$WORK/c22_shown.txt"
    if [ "$lang" = py ]; then
      check_py "$tag: the conceal is on the screen (a match, a syntax item and extmarks)" "$WORK/c22_shown.txt" <<PY
ok = "λ" in text and "≠" in text and "∅" in text and "lambda" not in text.replace("lambda ", "", 0).split("q")[0][:0]
detail = text
PY
    else
      check_py "$tag: the conceal is on the screen (a treesitter query)" "$WORK/c22_shown.txt" <<PY
ok = "λ" in text
detail = text
PY
    fi
    rb_capture "$WORK/c22_off.txt" "$WORK/c22_on.txt"
    rb_compare "$tag" "$WORK/c22_off.txt" "$WORK/c22_on.txt" "$cols" 20
    # Enter on a hidden line: edit mode shows the text of the cursor's line in insert mode
    lua_cmd 'vim.fn.search("lambda") vim.cmd("redraw!")'
    k Enter
    render_quiet
    lua_cmd 'vim.fn.search("lambda") vim.cmd("redraw!")'
    k i
    settle_cap "$WORK/c22_i_on.txt"
    k F5
    settle_cap "$WORK/c22_i_off.txt"
    k F6
    k Escape
    rb_compare "$tag, insert mode on a hidden line" "$WORK/c22_i_off.txt" "$WORK/c22_i_on.txt" "$cols" 20
    if [ -n "${C22_SWEEP:-}" ]; then
      # the sweep: C22_LINES random lines (C22_SEED), the screen read page by page from the top, to the page that shows the
      # buffer's last line (what a page past it shows is two source rows or none: there is nothing to read there). That page
      # may hold as few as one source row; the others at least five.
      local pg ended=""
      k Escape
      lua_cmd 'vim.cmd("normal! gg") vim.cmd("redraw!")'
      for pg in $(seq 1 "${C22_PAGES:-16}"); do
        rb_capture "$WORK/c22_sw_off.txt" "$WORK/c22_sw_on.txt"
        lua_cmd '__rec("c22end " .. (vim.fn.line("w$") == vim.fn.line("$") and 1 or 0))'
        if grep '^c22end ' "$WORK/rec" | tail -1 | grep -q ' 1$'; then
          rb_compare "$tag, sweep page $pg (the last)" "$WORK/c22_sw_off.txt" "$WORK/c22_sw_on.txt" "$cols" 1
          ended=1
          break
        fi
        rb_compare "$tag, sweep page $pg" "$WORK/c22_sw_off.txt" "$WORK/c22_sw_on.txt" "$cols" 5
        lua_cmd 'vim.cmd([[execute "normal! \<C-f>"]]) vim.cmd("redraw!")'
      done
      [ -n "$ended" ] || fail_later "$tag: the sweep ended before the buffer's last line was on a page (C22_PAGES=${C22_PAGES:-16})"
    elif [ "$lang" = lua ]; then
      lua_cmd "vim.cmd('luafile $WORK/rbkeys.lua')"
      lua_cmd 'vim.api.nvim_win_set_cursor(0, { 3, 2 })'
      rb_type_loop "$tag"
      rb_work "$tag"
      rb_key_time "$tag" ", a conceal query on every line"
      k Escape
      rb_cold "$tag, a cold page with a conceal query on every line"
    fi
    quit_nb
  done
}

# ── case 25: the screen after a render is the screen :redraw! draws (D16) ────────────────────────────────
# No command is typed between a change and the capture of the screen it leaves: a typed ":" opens the command line, and
# the window handlers of cellmode.lua repaint the whole window on the events that brings, which would hide a row the
# render left stale. Changes that are not keys are made by <F4>, a mapping that runs the Lua in $WORK/d16_act.lua (in
# normal and insert mode alike), and the renders are counted by a timer that writes the count to $WORK/rn.
# d16_lua writes the helpers of the case: <F4>, <F8> (:redraw! with the mode kept), the timer, a busy state set the way
# a run sets it, the ticker's timer stopped (its tick is a render too: the ticks that came have been drawn, and the
# captures are of the same moment)
d16_lua() {
  cat > "$WORK/d16.lua" <<LUA
local WORK = "$WORK"
vim.keymap.set({ "n", "i" }, "<F4>", function() dofile(WORK .. "/d16_act.lua") end)
vim.keymap.set({ "n", "i" }, "<F8>", function() vim.cmd("redraw!") end)
local tm = vim.uv.new_timer()
tm:start(0, 100, vim.schedule_wrap(function()
  local f = io.open(WORK .. "/rn.tmp", "w")
  f:write(tostring(require("jupynvim.notebook.render")._render_n))
  f:close()
  os.rename(WORK .. "/rn.tmp", WORK .. "/rn")
end))
function _G.__d16_busy(on)
  local nb = require("jupynvim.notebook").get(0)
  local id = nb.cells[1].id
  nb.cell_state[id] = nb.cell_state[id] or {}
  nb.cell_state[id].exec_state = on and "busy" or "idle"
  nb.cell_state[id].started_at = on and vim.uv.hrtime() or nil
  require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(0))
end
function _G.__d16_freeze()
  local nb = require("jupynvim.notebook").get(0)
  if nb._tick_timer then nb._tick_timer:stop() end
end
function _G.__d16_cursor(cell, off)
  local r = require("jupynvim.notebook.cellmode").ranges(0)[cell]
  vim.api.nvim_win_set_cursor(0, { r.start + 1 + (off or 0), 0 })
end
-- the cell of an id and its run state
function _G.__d16_cell(id)
  local nb = require("jupynvim.notebook").get(0)
  for _, c in ipairs(nb.cells) do
    if c.id == id then return c, nb.cell_state[id] or {} end
  end
end
-- a run of the cell of an id is over (the one started after __d16_run(id) noted the last start), or under way with
-- its output gone and nothing printed yet
function _G.__d16_run(id)
  local _, st = __d16_cell(id)
  _G.__d16_prev = st.started_ns or false
  local r = require("jupynvim.notebook.cellmode").ranges(0)
  for i, c in ipairs(require("jupynvim.notebook").get(0).cells) do
    if c.id == id then vim.api.nvim_win_set_cursor(0, { r[i].start + 1, 0 }) end
  end
  vim.cmd("JupynvimRunCell")
end
function _G.__d16_done(id)
  local _, st = __d16_cell(id)
  return st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= __d16_prev and st.duration_ns ~= nil
end
function _G.__d16_running(id)
  local c, st = __d16_cell(id)
  return st.exec_state == "busy" and st.started_ns ~= __d16_prev and #(c.outputs or {}) == 0
end
-- the screen row of the last source line of cell IDX
function _G.__d16_last_row(idx)
  local r = require("jupynvim.notebook.cellmode").ranges(0)[idx]
  local last = math.max(r.stop, r.start + 1)
  __rec(("d16f %d"):format(vim.fn.screenpos(vim.api.nvim_get_current_win(), last, 1).row))
end
-- The marks of the border namespace against those of the same render after a clear (the module's own mark_full,
-- kept before (16) wraps it to count the layout guard's calls): each mark as row, column and details, in Neovim's
-- order, which is the order it draws the marks of one row in. With NORM the run time of a busy cell is taken out.
local mark_full = require("jupynvim.notebook.markdiff").mark_full
function _G.__d16_rebuild(norm)
  local nb = require("jupynvim.notebook").get(0)
  local function dump()
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(nb.buf, nb.border_ns, 0, -1, { details = true })) do
      local d = m[4]
      d.ns_id = nil
      local line = m[2] .. ":" .. m[3] .. " " .. vim.inspect(d, { newline = " ", indent = "" })
      if norm ~= "" then
        line = line:gsub("%d+m %d+s", "Ns"):gsub("%d+%.%ds", "Ns"):gsub("%d+s", "Ns")
        local n
        repeat line, n = line:gsub("──", "─") until n == 0   -- (a pattern repeats a byte, not a character)
      end
      out[#out + 1] = line
    end
    return out
  end
  local before = dump()
  mark_full(nb)
  require("jupynvim.notebook.render").refresh_sync(nb, vim.fn.bufwinid(nb.buf))
  local after = dump()
  local bad = {}
  for i = 1, math.max(#before, #after) do
    if before[i] ~= after[i] and #bad < 3 then
      bad[#bad + 1] = ("mark %d of %d\n  pass   %s\n  clear  %s"):format(i, #before, before[i] or "-", after[i] or "-")
    end
  end
  local f = io.open(WORK .. "/d16m.tmp", "w")
  f:write(#bad == 0 and ("same " .. #before .. " marks") or table.concat(bad, "\n"))
  f:close()
  os.rename(WORK .. "/d16m.tmp", WORK .. "/d16m")
end
LUA
}
# d16_act CODE: the Lua, run by <F4> (no command typed)
d16_act() {
  printf '%s\n' "$1" > "$WORK/d16_act.lua"
  tmux send-keys -t "=$S:" F4
  sleep 0.3
}
# d16_quiet: the render count has not moved for 1.2 s (10 tries at most)
d16_quiet() {
  local a b n=0
  while [ "$n" -lt 10 ]; do
    a="$(cat "$WORK/rn" 2>/dev/null)"
    sleep 1.2
    b="$(cat "$WORK/rn" 2>/dev/null)"
    [ -n "$a" ] && [ "$a" = "$b" ] && return 0
    n=$((n + 1))
  done
  fail_later "renders never went quiet"
  return 1
}
# d16_step TAG [norm]: the renders a change brought have run; the window's rows now (escapes included) against the rows
# after :redraw! (through <F8>); with "norm" the run time of a busy cell, which the ticker moves between two readings,
# is taken out of both (with the bottom border's fill beside it, which a clear's render takes again). Then the marks
# against those of the same render after a clear, and the rows that render draws
# (after :redraw!) against the rows now: :redraw! draws the same marks again, so only this sees a mark of the pass that
# a clear would have made otherwise (its gravity, its place among the marks of its position). The step after it starts
# from the marks of the clear, which were the pass's own when the check holds.
d16_step() {
  local tag="$1" norm="${2:-}"
  [ "$norm" = norm ] || d16_quiet
  settle_cap "$WORK/d16_a.txt" cape
  tmux send-keys -t "=$S:" F8
  sleep 0.6
  settle_cap "$WORK/d16_b.txt" cape
  check_py "$tag: every row of the window equals the screen after :redraw!, colors included" "$WORK/d16_a.txt" <<PY
import re
H = int("${D16_H:-80}")
def rows(path):
    r = open(path, encoding="utf-8").read().split("\n")
    r = (r + [""] * H)[:H - 1]          # the command line (the last row) shows the command typed, not the window
    return [re.sub(r"\d+\.\ds", "Ns", l) if "$norm" else l for l in r]
a, b = rows("$WORK/d16_a.txt"), rows("$WORK/d16_b.txt")
bad = [i for i in range(len(a)) if a[i] != b[i]]
ok = not bad and any("╰" in l for l in a)
detail = "\n".join("row %d\n  now      %r\n  redraw!  %r" % (i + 1, a[i], b[i]) for i in bad[:4]) or "no frame on the screen"
PY
  rm -f "$WORK/d16m"
  d16_act "__d16_rebuild('$norm')"
  local n=0
  while [ ! -e "$WORK/d16m" ] && [ "$n" -lt 30 ]; do sleep 0.1; n=$((n + 1)); done
  [ "$norm" = norm ] || d16_quiet
  tmux send-keys -t "=$S:" F8
  sleep 0.6
  settle_cap "$WORK/d16_c.txt" cape
  check_py "$tag: the marks, and every row of the window, equal those of the same render after a clear" "$WORK/d16_a.txt" <<PY
import os, re
H = int("${D16_H:-80}")
def rows(path):
    r = open(path, encoding="utf-8").read().split("\n")
    r = (r + [""] * H)[:H - 1]
    return [re.sub("─+", "─", re.sub(r"\d+m \d+s|\d+\.\ds|\d+s", "Ns", l)) if "$norm" else l for l in r]
a, c = rows("$WORK/d16_a.txt"), rows("$WORK/d16_c.txt")
m = open("$WORK/d16m", encoding="utf-8").read() if os.path.exists("$WORK/d16m") else "the check never ran"
bad = [i for i in range(len(a)) if a[i] != c[i]]
ok = not bad and m.startswith("same ")
detail = (m if not m.startswith("same ") else "") + "\n" + "\n".join(
    "row %d\n  now           %r\n  after clear   %r" % (i + 1, a[i], c[i]) for i in bad[:4])
PY
}
# d16_until LUA SECS WHAT: until the Lua expression is true in the open nvim (read through <F4>), SECS at most
d16_until() {
  local end=$((SECONDS + $2))
  while :; do
    d16_act "__rec('d16u ' .. tostring($1))"
    grep '^d16u ' "$WORK/rec" 2>/dev/null | tail -1 | grep -q 'true' && return 0
    [ "$SECONDS" -ge "$end" ] && { fail_later "case 25: $3 within $2 s"; return 1; }
  done
}
# d16_frame IDX TAG: under the last source line of cell IDX the blank row inside the frame (no bottom border, the
# right border at its end), then the bottom border (CB-12)
d16_frame() {
  d16_act "__d16_last_row($1)"
  sleep 0.2
  settle_cap "$WORK/d16_f.txt"
  check_py "$2: under the cell's last line the blank row inside the frame, then the bottom border" "$WORK/d16_f.txt" <<PY
r = [l.split() for l in open("$WORK/rec", encoding="utf-8").read().split("\n") if l.startswith("d16f ")]
row = int(r[-1][1]) if r else 0
spacer = lines[row] if 0 < row < len(lines) else ""
footer = lines[row + 1] if 0 < row + 1 < len(lines) else ""
ok = row > 0 and "╰" not in spacer and spacer.rstrip().endswith("│") and "╰" in footer
detail = "screen row %d is the last line; the two rows under it:\n  %r\n  %r" % (row, spacer, footer)
PY
}
# d16_keys TAG KEY...: the keys, then the step
d16_keys() {
  local tag="$1"; shift
  k "$@"
  d16_step "$tag"
}
# d16_lines TAG: the buffer holds as many lines as when __n16 was set (a join the layout guard takes back leaves none behind),
# and the guard did put a separator back since the last reading (mark_full ran: the writer this member is about)
d16_lines() {
  d16_act '__rec("n16 " .. vim.api.nvim_buf_line_count(0) .. " " .. __n16 .. " " .. (__mf - __mf_seen)) __mf_seen = __mf'
  sleep 0.2
  check_py "$1: the buffer's line count is as before, and a separator was put back and hidden at once (mark_full ran)" "$WORK/rec" <<PY
r = [l.split() for l in lines if l.startswith("n16 ")]
ok = bool(r) and r[-1][1] == r[-1][2] and int(r[-1][3]) >= 1
detail = "line count now, before, mark_full calls: %r" % r[-2:]
PY
}
d16_nb() {
  nbgen d16 "$WORK/d16.ipynb"
  rm -rf "$WORK/state"; rm -f "$WORK/rec" "$WORK/rn"
  open_nb d16.ipynb "${1:-80}" "${D16_H:-80}" "x = 1"
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/d16.lua')"
}
case_25() {
  d16_lua
  cp "$WORK/init.lua" "$WORK/init.lua.d16"
  # the cap that cuts a 40 line output at 12 lines (the saved output of the last cell)
  echo 'require("jupynvim").config.max_output_lines = 12 require("jupynvim.notebook").max_output_lines = 12' >> "$WORK/init.lua"
  D16_H=80
  d16_nb 80
  d16_step "after the open (the buffer setup's pre-conceal, the widget bars over output rows, the cut output's marks)"
  # (9b) a cell opened with a saved output run again, printing nothing: its output region goes at the run's start with
  # the marks of the open (made after a clear), and the footer takes the slot of the blank row's mark where it stands
  d16_frame 5 "(9b) a cell opened with a saved output (setup)"
  d16_act '__d16_run("c6")'
  d16_until '__d16_done("c6")' 30 "the cell with a saved output that prints nothing never finished its run"
  sleep 0.5
  d16_frame 5 "(9b) a cell opened with a saved output run again, nothing printed"
  d16_step "(9b) a cell opened with a saved output run again, nothing printed"
  # (9c) printed late: while the run waits for the file d16go the output is gone and nothing is printed yet
  rm -f "$WORK/d16go"
  d16_act '__d16_run("c7")'
  d16_until '__d16_running("c7")' 10 "the cell that prints late never started"
  d16_frame 6 "(9c) a cell with a saved output run again, before it prints"
  d16_step "(9c) a cell with a saved output run again, before it prints" norm
  touch "$WORK/d16go"
  d16_until '__d16_done("c7")' 30 "the cell that prints late never finished"
  wait_screen "'late' in ''.join(l for l in lines if 'print' not in l)" 10 || fail_later "case 25: the late output never showed"
  d16_frame 6 "(9c) printed late"
  d16_step "(9c) printed late"
  # (9d) run (above), a cell added (a full rebuild), run again: broken while it runs, before the fix
  d16_act '__d16_cursor(6)'
  d16_keys "(9d) a cell added below the cell that prints late" b
  rm -f "$WORK/d16go"
  d16_act '__d16_run("c7")'
  d16_until '__d16_running("c7")' 10 "the cell that prints late never started again"
  d16_frame 6 "(9d) run, a cell added, run again: before it prints"
  d16_step "(9d) run, a cell added, run again: before it prints" norm
  touch "$WORK/d16go"
  d16_until '__d16_done("c7")' 30 "the cell that prints late never finished its second run"
  wait_screen "'late' in ''.join(l for l in lines if 'print' not in l)" 10 || fail_later "case 25: the late output never showed again"
  d16_frame 6 "(9d) run, a cell added, run again: printed"
  d16_step "(9d) run, a cell added, run again: printed"
  d16_act '__d16_cursor(7)'
  d16_keys "(9d) the added cell deleted" d d
  # (14) the window one column narrower: every spacer's width
  tmux resize-window -t "=$S:" -x 79 -y 80
  sleep 1
  d16_step "(14) the window one column narrower"
  tmux resize-window -t "=$S:" -x 80 -y 80
  sleep 1
  d16_step "(14) and back"
  # (17) :colorscheme
  d16_act 'vim.cmd("colorscheme desert")'
  d16_step "(17) :colorscheme desert"
  d16_act 'vim.cmd("colorscheme default")'
  d16_step "(17) :colorscheme default"
  # (5) j and k across cells in command mode
  d16_keys "(5) j to cell 2" j
  d16_keys "(5) j to the markdown cell" j
  d16_keys "(5) k back to cell 2" k
  d16_keys "(5) k to cell 1" k
  # (6) Enter and Esc on a code cell
  d16_keys "(6) Enter on a code cell" Enter
  d16_keys "(6) Esc on a code cell" Escape
  # (7) Enter and Esc on a markdown cell
  d16_act '__d16_cursor(3)'
  d16_step "(7) the markdown cell selected"
  d16_keys "(7) Enter on a markdown cell (boxed while edited)" Enter
  d16_keys "(7) Esc on a markdown cell" Escape
  # (9) a text output arriving (a real run), (10) an image output arriving
  d16_act '__d16_cursor(1) vim.cmd("JupynvimRunCell")'
  wait_screen "'t1' in ''.join(l for l in lines if 'print' not in l)" 40 || fail_later "case 25: the cell never printed t1"
  sleep 1
  d16_step "(9) a text output arrived"
  d16_act '__d16_cursor(2) vim.cmd("JupynvimRunCell")'
  wait_screen "'\U0010EEEE' in text" 40 || fail_later "case 25: the image rows never showed"
  sleep 1
  d16_step "(10) an image output arrived"
  # (1) a character typed in a code cell, (2) Enter in the middle of a cell, (3) o on a last line
  d16_act '__d16_cursor(1)'
  k Enter
  d16_act 'vim.api.nvim_win_set_cursor(0, { vim.fn.line("."), 3 })'
  k i
  tmux send-keys -t "=$S:" -l x
  d16_step "(1) a character typed in a code cell"
  k Enter
  d16_step "(2) Enter in the middle of a cell"
  k Escape
  d16_step "(2) Esc after it (command mode)"
  d16_act '__d16_cursor(1, 3)'
  k Enter
  k o
  d16_step "(3) o on a cell's last line"
  tmux send-keys -t "=$S:" -l z
  d16_step "(3) a character typed on the new last line"
  k Escape
  k Enter
  # (4) dd of a last line (edit mode, normal)
  d16_act '__d16_cursor(1, 3)'
  k d d
  d16_step "(4) dd of a cell's last line"
  k Escape
  d16_step "(4) Esc after it"
  # (16) the layout guard puts a separator back and hides it at once (conceal_seps, which asks for a full rebuild of the
  # marks: mark_full), on cell 4 (two lines and a saved output) in its edit box, each change leaving the buffer as it was:
  # J on the cell's last line (the separator below is pulled up and put back), <Del> at the end of that line in insert
  # mode, <BS> at column 0 of the cell's first line in insert mode (the separator above)
  d16_act '__d16_cursor(4, 1)'
  k Enter
  d16_act '__d16_cursor(4, 1) __n16, __mf, __mf_seen = vim.api.nvim_buf_line_count(0), 0, 0 local MDm = require("jupynvim.notebook.markdiff") local real = MDm.mark_full MDm.mark_full = function(...) __mf = __mf + 1 return real(...) end __mf_real = real'
  k J
  d16_step "(16) J on the last line of a cell in its edit box: the separator below pulled up and put back"
  d16_lines "(16) J"
  d16_act '__d16_cursor(4, 1)'
  k A
  k Delete
  d16_step "(16) <Del> at the end of the cell's last line in insert mode"
  d16_lines "(16) <Del>"
  k Escape
  d16_act '__d16_cursor(4, 0)'
  k I
  k BSpace
  d16_step "(16) <BS> at column 0 of the cell's first line in insert mode"
  d16_lines "(16) <BS>"
  k Escape
  k Escape
  d16_step "(16) Esc, Esc: command mode again"
  d16_act 'require("jupynvim.notebook.markdiff").mark_full = __mf_real'
  # (18) typing in an edited markdown cell with a table
  d16_act '__d16_cursor(3)'
  d16_step "(18) the markdown cell selected"
  k Enter
  d16_act 'vim.api.nvim_win_set_cursor(0, { vim.fn.line(".") + 4, 2 })'
  k i
  tmux send-keys -t "=$S:" -l q
  d16_step "(18) a character typed in the table of an edited markdown cell"
  k Escape
  d16_step "(18) Esc: the table rendered again"
  k Escape
  d16_step "(18) Esc again: command mode"
  # (8) a run starts and ends: busy through the hook, with the ticker's ticks
  d16_act '__d16_busy(true)'
  sleep 1.8
  d16_act '__d16_freeze()'
  sleep 0.6
  d16_step "(8) a busy cell after the ticker's ticks" norm
  d16_act '__d16_busy(false)'
  d16_step "(8) the cell idle again"
  # (9) and (10) the outputs cleared
  d16_act '__d16_cursor(1) vim.cmd("JupynvimClearCellOutput")'
  d16_step "(9) the text output cleared"
  d16_act '__d16_cursor(2) vim.cmd("JupynvimClearCellOutput")'
  d16_step "(10) the image output cleared"
  # (11) a cell added above and below, moved, deleted; (12) undo and redo of the delete
  d16_act '__d16_cursor(4)'
  d16_step "(11) cell 4 selected"
  d16_keys "(11) a cell added above" a
  d16_keys "(11) a cell added below" b
  type_text '\nj'
  d16_step "(11) a cell moved down"
  type_text '\nk'
  d16_step "(11) a cell moved up"
  d16_keys "(11) a cell deleted" d d
  d16_keys "(12) undo of the delete" u
  d16_keys "(12) redo" C-r
  # (13) a cell's type changed
  d16_act '__d16_cursor(1)'
  type_text '\nm'
  d16_step "(13) a code cell made markdown"
  type_text '\ny'
  d16_step "(13) and made code again"
  # (19) the output cut, expanded, hidden
  d16_act 'local r = require("jupynvim.notebook.cellmode").ranges(0) vim.api.nvim_win_set_cursor(0, { r[#r].start + 1, 0 })'
  d16_step "(19) the cut output: its marker line and the hint"
  type_text '\no'
  d16_step "(19) expanded"
  type_text '\no'
  d16_step "(19) cut again"
  type_text '\nO'
  d16_step "(19) hidden"
  type_text '\nO'
  d16_step "(19) shown again"
  # (16) a refresh puts the separators back (the pre-conceal), (15) a second window on the buffer
  type_text '\nL'
  d16_step "(16) the notebook refreshed"
  d16_act 'vim.cmd("vsplit")'
  d16_step "(15) a second window on the buffer"
  d16_act '__d16_cursor(1)'
  d16_keys "(15) j in the second window" j
  d16_act 'vim.cmd("only")'
  d16_step "(15) back to one window"
  cp "$WORK/init.lua.d16" "$WORK/init.lua"
  quit_nb
}


# case 26 (D17): a row of the window's top belongs to the topline. With the filler rows under the line above the
# topline hidden in whole or part (a view that starts at a cell separator, a line after another plugin's virtual
# lines), Neovim hands the statuscolumn the line above for the first rows of the topline, so a stray piece of the
# previous cell's frame (its last line's relative number and left border) sat above the next cell's top border.
# d17.lua defines, in the nvim under test, the oracle: __d17(tag) reads the 7 cells of each row the window's topline
# holds from the screen Neovim drew (screenstring, after redraw!) and compares them with what
# CellMode._statuscol_for gives for the topline and the row's virtual number, and, with all the filler shown, the
# first filler row with the one under the line above; __d17_sweep() does that for every cell separator and every
# topfill of a notebook; __d17_f* run a wrapped line after another plugin's virtual lines, 'smoothscroll' on or off.
# Every reading is a line "d17 TAG ok|BAD top=T tf=F skip=S rows=N detail" in $WORK/rec.
d17_lua() {
  cat > "$WORK/d17.lua" <<'LUA'
local C = require("jupynvim.notebook.cellmode")
local function strip(s) return (s:gsub("%%#[^#]*#", ""):gsub("%%%*", "")) end
local function gutter(win, row)
  local sp = vim.fn.win_screenpos(win)
  local t = ""
  for c = 0, C.GUTTER - 1 do
    local ch = vim.fn.screenstring(sp[1] + row - 1, sp[2] + c)
    t = t .. (ch == "" and " " or ch)
  end
  return t
end
local function nlines(win, top, o)
  o = o or {}
  o.start_row, o.end_row = top - 1, top - 1
  return vim.api.nvim_win_text_height(win, o)
end
-- the oracle: returns ok, rows checked, detail
local function oracle()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local v = vim.fn.winsaveview()
  local top, tf, skip = v.topline, v.topfill, v.skipcol
  local H = vim.api.nvim_win_get_height(win)
  local vis = nlines(win, top, { start_vcol = skip }).all
  local bad, checked = {}, 0
  for k = 0, vis - 1 do
    local r = tf + 1 + k
    if r > H then break end
    local want, got = strip(C._statuscol_for(buf, top, k)), gutter(win, r)
    if k == 0 and skip > 0 then want, got = vim.fn.strcharpart(want, 3), vim.fn.strcharpart(got, 3) end
    checked = checked + 1
    if want ~= got then bad[#bad + 1] = ("row %d (virtnum %d) has %q, want %q"):format(r, k, got, want) end
  end
  -- all the filler shown: its first row, the blank row under the cell's last line, keeps the line above's gutter
  local F = nlines(win, top).fill
  if tf > 0 and tf == F and top > 1 then
    local want = strip(C._statuscol_for(buf, top - 1, -F))
    if want:find("\u{2502}", 1, true) then
      checked = checked + 1
      local got = gutter(win, 1)
      if want ~= got then bad[#bad + 1] = ("row 1 (the filler under line %d) has %q, want %q"):format(top - 1, got, want) end
    end
  end
  return #bad == 0, checked, table.concat(bad, "; "), top, tf, skip
end
function _G.__d17(tag)
  vim.cmd("redraw!")
  local ok, n, detail, top, tf, skip = oracle()
  __rec(("d17 %s %s top=%d tf=%d skip=%d rows=%d %s"):format(tag, ok and "ok" or "BAD", top, tf, skip, n, detail))
end
function _G.__d17_view()
  local v = vim.fn.winsaveview()
  _G.__d17_v = v
  __rec(("d17v %d %d %s"):format(v.topline, v.topfill, vim.api.nvim_buf_get_lines(0, v.topline - 1, v.topline, false)[1]))
end
-- the view of the last __d17_view with TF rows of filler, the cursor a few lines below
function _G.__d17_at(tf)
  local v = _G.__d17_v
  vim.fn.winrestview({ topline = v.topline, topfill = tf, skipcol = 0, lnum = v.topline + 3, col = 0 })
end
-- the cell separators by kind: a (after code with no output), c (an output separator), d (after a text output),
-- e (after a markdown cell)
local function seps()
  local win = vim.api.nvim_get_current_win()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local out = {}
  for i, t in ipairs(lines) do
    local kind
    if t == "# %%[jupynvim:out]" then
      kind = "c"
    elseif t == "# %%[jupynvim:cell-sep]" and i > 1 then
      local F = nlines(win, i).fill
      kind = F >= 3 and "a" or ((lines[i - 1] or ""):match("^  out") and "d" or "e")
    end
    if kind then out[#out + 1] = { line = i, kind = kind, fill = nlines(win, i).fill } end
  end
  return out
end
function _G.__d17_sweep()
  local win = vim.api.nvim_get_current_win()
  local n = vim.api.nvim_buf_line_count(0)
  local tot = {}
  for _, s in ipairs(seps()) do
    local t = tot[s.kind] or { n = 0, bad = 0, skipped = 0, first = nil }
    tot[s.kind] = t
    -- the cursor on the separator (the cell above is the selected one: its bar is in the gutter of its lines) and two
    -- lines below it (the next cell is)
    for _, cur in ipairs({ s.line, s.line + 2 }) do
      for tf = 0, s.fill do
        vim.fn.winrestview({ topline = s.line, topfill = tf, skipcol = 0, lnum = math.min(cur, n), col = 0 })
        vim.cmd("redraw!")
        local v = vim.fn.winsaveview()
        if v.topline ~= s.line or v.topfill ~= tf then
          t.skipped = t.skipped + 1
        else
          local ok, rows, detail = oracle()
          t.n = t.n + rows
          if not ok then
            t.bad = t.bad + 1
            t.first = t.first or ("line %d topfill %d cursor %d: %s"):format(s.line, tf, cur, detail)
          end
        end
      end
    end
  end
  for _, kind in ipairs({ "a", "c", "d", "e" }) do
    local t = tot[kind] or { n = 0, bad = 0, skipped = 0 }
    __rec(("d17sweep %s rows=%d bad=%d skipped=%d %s"):format(kind, t.n, t.bad, t.skipped, t.first or ""))
  end
end
-- the first separator of a kind with TF rows of filler, as a view to capture
function _G.__d17_goto(kind, tf)
  local n = vim.api.nvim_buf_line_count(0)
  for _, s in ipairs(seps()) do
    if s.kind == kind and tf <= s.fill then
      vim.fn.winrestview({ topline = s.line, topfill = tf, skipcol = 0, lnum = s.line, col = 0 })
      vim.cmd("redraw!")
      __d17_view()
      return
    end
  end
  __rec("d17v none")
end
-- (f): line 3 of the first cell follows line 2, which has three rows of another plugin's virtual lines (a diagnostic
-- line, a multi-line suggestion), the filler shown whole; <C-e> then takes them away one row at a time and goes on
-- into the wrapped line (with 'smoothscroll' a row at a time)
function _G.__d17_f_setup(ss)
  local ns = vim.api.nvim_create_namespace("d17f")
  vim.api.nvim_buf_clear_namespace(0, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(0, ns, 1, 0, { virt_lines = {
    { { "diagnostic one", "DiagnosticError" } }, { { "diagnostic two", "DiagnosticError" } }, { { "diagnostic three", "DiagnosticError" } } } })
  vim.wo.smoothscroll = ss
  vim.fn.winrestview({ topline = 3, topfill = 3, skipcol = 0, lnum = 8, col = 0 })
end
function _G.__d17_f_end()
  vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace("d17f"), 0, -1)
  vim.wo.smoothscroll = false
end
LUA
}
# d17_check NAME TAG: the oracle read the view as it is: ok (with the rows it checked)
d17_check() {
  local name="$1" tag="$2" line
  lua_cmd "__d17('$tag')"
  line="$(grep "^d17 $tag " "$WORK/rec" | tail -1)"
  case "$line" in
    "d17 $tag ok"*) echo "ok $name (${line#d17 $tag ok })" ;;
    *) fail_later "$name: ${line:-no reading}" ;;
  esac
}
# d17_stray NAME FILE: no row of the capture holds a piece of a frame (the left border in the gutter's border
# column) with no text and no right border: what a gutter of the line above looks like over a separator
d17_stray() {
  check_py "$1" "$2" <<'PY'
W = 50
bad = [i + 1 for i, l in enumerate(lines) if len(l) > 5 and l[5] == "│" and l[6:W - 1].strip() == "" and (len(l) < W or l[W - 1] != "│")]
ok = not bad
detail = "rows %s hold a left border with no text and no right border" % bad
PY
}
case_26() {
  nbgen jump:40 "$WORK/jump40.ipynb"; nbgen jumpmix:12 "$WORK/jumpmix.ipynb"
  d17_lua
  rm -rf "$WORK/state"; rm -f "$WORK/rec"
  open_nb jump40.ipynb 50 40 '#1 '
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/d17.lua')"
  # (a) G: the view starts at a cell separator, the filler under the line above it all hidden
  k G
  nv_sync
  lua_cmd '__d17_view()'
  check_py "(a) G in the notebook of 40 cells reaches a view that starts at a cell separator with topfill 0" "$WORK/rec" <<'PY'
rows = [l.split(None, 3) for l in lines if l.startswith("d17v ")]
ok = bool(rows) and rows[-1][1] != "1" and rows[-1][2] == "0" and rows[-1][3] == "# %%[jupynvim:cell-sep]"
detail = "view readings: %r" % rows
PY
  settle_cap "$WORK/c26_G.txt"
  check_py "(a) G: row 1 holds no left border and a blank gutter, row 2 the next cell's top border" "$WORK/c26_G.txt" <<'PY'
ok = "│" not in lines[0] and lines[0][:7].strip() == "" and "╭" in lines[1]
detail = "rows 1 and 2: %r %r" % (lines[0], lines[1])
PY
  d17_stray "(a) G: no row holds a stray piece of the left frame" "$WORK/c26_G.txt"
  rb_capture "$WORK/c26_off.txt" "$WORK/c26_on.txt"
  rb_compare "(a) G" "$WORK/c26_off.txt" "$WORK/c26_on.txt" 50 8
  d17_check "(a) G: every row of the topline has the gutter _statuscol_for gives" "a-G"
  # (b) the same separator with one row and two rows of the filler shown (fill less than all of it)
  local tf
  for tf in 1 2; do
    lua_cmd "__d17_at($tf)"
    settle_cap "$WORK/c26_b$tf.txt"
    d17_stray "(b) topfill $tf: no row holds a stray piece of the left frame" "$WORK/c26_b$tf.txt"
    d17_check "(b) topfill $tf: every row of the topline has the gutter _statuscol_for gives" "b-tf$tf"
  done
  lua_cmd "__d17_at(3)"
  settle_cap "$WORK/c26_b3.txt"
  d17_check "(b) topfill 3 (all of the filler): the blank row under the last line keeps its gutter, the separator its own" "b-tf3"
  # (f) a wrapped line after another plugin's virtual lines, taken through by <C-e>, 'smoothscroll' on and off
  local ss i
  for ss in true false; do
    lua_cmd "__d17_f_setup($ss)"
    for i in 0 1 2 3 4 5 6 7; do
      [ "$i" -gt 0 ] && { k C-e; nv_sync; }
      settle_cap "$WORK/c26_f$i.txt"
      d17_stray "(f) smoothscroll $ss, <C-e> x$i: no row holds a stray piece of the left frame" "$WORK/c26_f$i.txt"
      d17_check "(f) smoothscroll $ss, <C-e> x$i: every row of the topline has the gutter _statuscol_for gives" "f-$ss-$i"
    done
    lua_cmd '__d17_f_end()'
  done
  quit_nb

  # (a) to (e) in a notebook with cells of every kind: every cell separator, every topfill, and a capture of each
  open_nb jumpmix.ipynb 50 40 '#1 '
  render_quiet
  lua_cmd "vim.cmd('luafile $WORK/d17.lua')"
  lua_cmd '__d17_sweep()'
  local kind
  for kind in a c d e; do
    check_py "(${kind}) every cell separator of the kind, every topfill: the gutter of each row of the topline" "$WORK/rec" <<PY
rows = [l.split(None, 5) for l in lines if l.startswith("d17sweep $kind ")]
r = dict(p.split("=") for p in rows[-1][2:5]) if rows else {}
ok = bool(rows) and int(r.get("rows", 0)) > 0 and r.get("bad") == "0"
detail = "reading: %r" % rows
PY
  done
  for kind in a c d e; do
    for tf in 0 1 2; do
      lua_cmd "__d17_goto('$kind', $tf)"
      grep -q '^d17v none' "$WORK/rec" && { rm -f "$WORK/rec.none"; continue; }
      settle_cap "$WORK/c26_$kind$tf.txt"
      d17_stray "($kind) a separator of the kind with topfill $tf: no row holds a stray piece of the left frame" "$WORK/c26_$kind$tf.txt"
      d17_check "($kind) a separator of the kind with topfill $tf: every row of the topline has the gutter _statuscol_for gives" "$kind-sep-tf$tf"
    done
  done
  quit_nb
}

case_27() {
  nbgen one "$WORK/one.ipynb"; nbgen mdfirst "$WORK/mdfirst.ipynb"
  local keys sel below top="'╭' in lines[0] and '#1' in lines[0]"
  # b and <leader>nb select the new cell 2 under the old one; a and <leader>na the new empty cell 1 above it
  for keys in b a '\nb' '\na'; do
    rm -rf "$WORK/state"
    open_nb one.ipynb 100 30 'o1 = 1'
    render_quiet
    top_view "one code cell, before $keys" "$top and 'o1 = 1' in lines[1]" command 1
    case "$keys" in
      *b) sel=2 below="'o1 = 1' in lines[1]" ;;
      *) sel=1 below="'│' in lines[1] and 'o1' not in lines[1]" ;;
    esac
    tmux send-keys -t "=$S:" -l "$keys"
    nv_sync
    top_view "one code cell, $keys adds a cell: row 1 is the first cell's top border" "$top and $below" command "$sel"
    sleep 1.5
    top_view "one code cell, $keys: 1.5 s later row 1 is still the top border" "$top and $below" command "$sel"
    quit_nb
  done
  rm -rf "$WORK/state"
  open_nb mdfirst.ipynb 100 30 'Title'
  render_quiet
  top_view "markdown first cell, before b" "'Title' in lines[1]" command 1
  k b
  top_view "markdown first cell, b adds a cell: its rows above line 1 stay on screen" "'Title' in lines[1]" command 2
  quit_nb
}

run_cases "$@"
finish "CELLBOX SCREEN"
