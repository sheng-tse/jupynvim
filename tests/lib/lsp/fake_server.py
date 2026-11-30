#!/usr/bin/env python3
"""A stdio language server for the LSP specs.

It runs as a process of its own (never in Neovim), so the client under test
is the real one: its sync kind, its capabilities, its environment and its
framing are what a real server gets.

    python3 -I fake_server.py --log FILE --caps JSON --name NAME

--log   every message in and out, one JSON line each, with a sequence number
        ({"seq": n, "dir": "in" | "out", "msg": {...}}). The first line is
        {"seq": 0, "env": {...}, "argv": [...], "name": NAME, "cwd": DIR}:
        the environment the server was started with (JULIA_PROJECT,
        JULIA_LOAD_PATH, R_LIBS, PATH) and the folder it runs in, so a spec
        can read what a server started by jupynvim would have been given.
--caps  the server capabilities, a JSON object. The default is
        {"textDocumentSync": {"openClose": true, "change": 1}}. A spec picks
        the sync kind with it: change 1 is Full, change 2 is Incremental.
--name  serverInfo.name, and the diagnostic `source`.
--push  a server with diagnosticProvider pushes the diagnostics of a cell
        document as well (ruff declares the provider and pushes).
--init-delay MS
        the server waits MS milliseconds before it answers initialize (a Julia
        server takes seconds): the client is started and not attached yet.
-e SCRIPT, --, trailing arguments
        a server started the way a Julia or R language server is
        (`julia --startup-file=no -e "using LanguageServer; ..." <project>`,
        `R --no-echo -e "languageserver::run()"`) takes the script after -e and
        any other argument and ignores them, as it ignores every unknown
        argument; the log's first line holds them all in "argv", so a spec reads
        what the plugin appended to the command. tests/lib/lsp/fake_ls.sh runs this
        server under the names julia, julia-lsp and R.
--exts  a comma-separated list of file extensions (".jl"): the server then
        reads a document only when its file URI ends in one of them, or when
        its URI is not a file one and its languageId is "julia", the way
        LanguageServer.jl (JuliaWorkspaces) does. It keeps every document it
        is sent (fake/state shows them), but publishes nothing for one it
        does not read and answers null to every request about it.
--edits the server answers the requests whose answer is an edit with one
        deterministic edit each, in whatever documents it holds (the
        notebook's one code view with the notebook's own URI in text mode, the
        cell documents with their cell URIs in notebook mode, any other
        document it was sent): see "With --edits" below.
--whole-doc
        with --edits, a text-mode server (it holds the notebook as one code view)
        that answers like pylsp: a rename, a formatting, a rangeFormatting, a
        code action's `edit` and the `fake.apply` command each answer ONE
        TextEdit that replaces the whole document, from 0:0 to the row after its
        last, with the changed document. A document is changed as follows
        (`whole_doc_text`): the rename writes the word at identifier boundaries
        as the new name; a formatting (and the edit of a code action and of
        fake.apply, which are the same change) turns a row `NAME=VALUE` into
        `NAME = VALUE`, re-indents every leading run of two spaces to four, takes
        one row off every run of two or more blank rows except the run directly
        above the last group of non-blank rows, and adds one blank row above that
        last group (cell 3 of the specs' notebook). The cell documents of a
        notebook-mode server are answered as --edits does.
--whole-doc-keep
        with --whole-doc: the whole-document edits of a code action (`fake: edit`,
        `fake: resolve`), of fake.apply and fake.applydc and the answer of
        willSaveWaitUntil are the first step of `whole_doc_text` alone (the rows
        tidied one by one) and keep every row, the blank rows included: the shape
        of a real code action's whole-document edit, which changes code rows only.
        Formatting, rangeFormatting and rename answer as --whole-doc gives them.
--fmt-black
        with --edits, a text-mode server that formats like black and styler do:
        formatting answers ONE TextEdit that replaces the whole document with the
        document normalized by `fmt_black_rows`, rangeFormatting ONE TextEdit that
        replaces the rows of the range (its start row to its end row, whole rows)
        with those rows normalized, rangesFormatting one such edit per range. The
        normalization, in this order: (1) each row: trailing spaces removed,
        `NAME=VALUE` written `NAME = VALUE`, a leading run of two-space indents
        written as four spaces per level, a `(` followed by spaces and spaces
        before a `)` removed; (2) the blank rows at the start and the end taken
        away; (3) a run of more than two blank rows made two; (4) before a row
        that starts with `def ` or `class ` and is not the first non-blank row:
        exactly two blank rows, above the comment rows (`#`) directly above it;
        (5) after the last row of a run of rows that start with `import ` or
        `from `, when the next row is not blank, an import or a comment: one
        blank row. These are what black and styler do to a code view that
        a line diff cannot place on the cells.
--fmt-dropc
        with --fmt-black, the rows whose first character that is not a space is
        `#` are left out of the result (a formatter that loses the comment rows
        a caller put in the text to tell where each part belongs).
--publish-debounce MS
        the diagnostics of a text document are published only once it has had no
        change for MS milliseconds (each change starts the wait again), the way
        pylsp lints a document 0.5 s after its last change and pyright starts its
        check again with each change: a document changed more often than every MS
        milliseconds is never published.
--pull-ids
        a pull of a text document (textDocument/diagnostic, with diagnosticProvider)
        is answered as a cell's is: {"kind": "full", "resultId", "items"}, and
        {"kind": "unchanged", "resultId"} when previousResultId is the id of its
        last answer and its items did not change since.
--autoimport
        a completion item `os` whose additionalTextEdits insert the row
        `import os` at row 0, column 0 of the document; with --autoimport-after N
        (which implies --autoimport) at row N, column 0: the way pyright adds an
        import when a completion that needs one is accepted. The item is
        answered to every textDocument/completion of a document the server holds
        and is resolved as it is.
--action-dc
        with --edits, the edit of the code actions "fake: edit" and (resolved) "fake: resolve" is
        `documentChanges`: one TextDocumentEdit of the document with the version the server holds
        for it, never `changes` (with --whole-doc the whole-document edit in that shape; the
        command fake.apply keeps its `changes`, as it always did).
--fixall-cells
        with --fixall, the code action of a cell of a notebook also carries "fake: fix all cells"
        (kind source.fixAll) whose edit is the fix of every cell of that notebook that changes
        as `changes`, and "fake: fix all cells dc" the same as `documentChanges` (each
        TextDocumentEdit with its cell's version): what a notebook-wide source.fixAll answers.
--autoimport-resolve
        with --autoimport: the item `os` carries no additionalTextEdits in the completion answer
        (its `data` names the import), and completionItem/resolve answers the item with them,
        as pyright does: the import is a resolve's edit.
--strict-resolve
        codeAction/resolve is answered the way ruff answers it: the server keeps every code
        action it answered (by title), and a resolve of one of them must carry the action's
        `edit` and `diagnostics` exactly as the server made them (its own document names, rows
        and versions; a `changes` that is a JSON object, never an array). It then answers the
        action as it made it. Any other resolve of a kept action is refused: an error answer
        (code -32602, "invalid type: sequence, expected a map" for a `changes` array, else
        "the action is not the one the server made: got <its edit and diagnostics>, made
        <the server's>") and a window/showMessage of type 1
        ("<NAME> failed to handle a request from the editor."), as ruff does. A resolve of an
        action it did not answer goes on as without the flag. With --edits the action
        "fake: edit" then also carries the diagnostic it fixes (the asked row, character 0
        to 1, message "fake: the fix of row N"), as a quickfix does. The same holds for
        completionItem/resolve: a resolve of a completion item the server answered (by label)
        must carry the item's textEdit and additionalTextEdits exactly as the server made
        them, else it is refused the same way ("the item is not the one the server made").
        With --autoimport the item `os` then also carries a textEdit: the word before the
        asked position replaced with `os`, as pyright's items do.
--fixall
        with --edits, a notebook-mode server (it holds the cells as documents)
        that fixes a cell the way ruff's Fix all does: a row `import os` or
        `import re` is taken away and a row `NAME=VALUE` is written
        `NAME = VALUE`; every other row, a magic, shell or help row among them,
        is kept as it is. The fix of a cell is ONE TextEdit from row 0, column 0
        to the row after its last changed row (to the end of the cell's last row
        when that row changed), its new text every row of that span as the fix
        writes it, so the rows the fix keeps above the last change (a magic row
        between two changed rows, a `%%time` row at the top) lie inside the edit.
        A codeAction of a cell adds the action "fake: fix all" (kind
        source.fixAll) carrying that edit; workspace/executeCommand `fake.fixall`
        (arguments [notebook or cell URI]) sends workspace/applyEdit with the fix
        of every cell of that notebook (or of that cell) that changes, as
        `changes`, and `fake.fixalldc` the same as `documentChanges` (each with
        its cell's version).
--willsave
        the server announces willSaveWaitUntil (textDocumentSync gets
        willSaveWaitUntil: true) and answers it with one edit (see below).
--save   the server announces willSave, willSaveWaitUntil and save with includeText
        (textDocumentSync gets willSave: true, willSaveWaitUntil: true and save:
        {includeText: true}), so Neovim sends textDocument/willSave, asks
        textDocument/willSaveWaitUntil and sends textDocument/didSave with the
        text when a document is written. willSaveWaitUntil about a text document
        (the notebook's code view in text mode) is answered by ONE TextEdit that
        replaces the whole document, from 0:0 to the row after its last, with the
        row `# saved` above the document's text, as a server that formats on save
        with one whole-document edit answers; about a cell document (notebook
        mode) it is answered null. Every willSave, willSaveWaitUntil, didSave
        (its `text` included) and notebookDocument/didSave is in the log as any
        message is, and fake/state shows the text of the last didSave as `saved`.
        With --edits it also answers textDocument/rangesFormatting: the row
        `# formatted` inserted at the first row of each range.
--other the server answers the locations and edits of a request about ANY
        document (a text document such as mod.py, the notebook's code view or a
        cell document) over every document it holds, cells of the open
        notebooks included, as ty does from a module: see "With --other,
        --disk and --norename-nb" below.
--disk  a text-mode server that also reads every *.ipynb file of its workspace
        from disk, as basedpyright does: every location or edit answer adds
        the same occurrences named `<notebook file URI>#<n>` (n the index of
        the code cell in the file) at the cell's own rows and columns, beside
        the code view's exact entries when the notebook is open, alone when it
        is not (see below).
--workspace-diags
        with --disk: after the first document it is sent the server publishes
        one diagnostic for `<notebook file URI>#0` (what basedpyright does with
        diagnosticMode "workspace").
--norename-nb
        a rename answers no edit in the notebook (its cells, its code view, its
        `#<n>` entries); references and every other answer keep it (what
        pyright does for a name another file defines).
--twin-doubles
        an R-like server (a spec runs it under the config name r_language_server, so
        that the bridge shows it the notebook as <notebook>.ipynb.R plus a twin under the
        notebook's own name) that holds both documents in its index, as languageserver
        0.3.18 does, and answers every request that names places with each place of the
        notebook under BOTH names (the `.R` name first, then the twin), a mod.R place
        once: see "With --twin-doubles" below.
--exit-delay MS
        the server ends MS milliseconds after its exit notification or the end
        of its input, not at once, as pyright-langserver does on a loaded
        machine: a client that quits without waiting leaves it running for
        that time.
--answer-delay MS
        the answer to every client request except initialize, shutdown and
        fake/* is computed when the request is read (on the text the server holds
        then) and sent MS milliseconds later, in order; notifications read
        meanwhile are applied as usual. A request is in flight for that time, so
        a spec can change the notebook while the server "thinks".
--rows  for every method of the text-mode answer list (see "With --rows"), the
        answer names the row of the first line of the asked document that holds
        `# MARK` (character 0 to its length, the document's own URI), in that
        method's shape (rename: when the word asked about is MARK; any other word
        is answered as --edits does), and every publishDiagnostics of a document
        it holds (on each change) and every pull of it carries one diagnostic on
        that row, with the version it computed on. The rows are the ones of the
        text the server holds when the request is read. (signatureHelp: one
        signature labelled `mark(x) row N`, N the row of `# MARK`.)
--rows-plain
        with --rows, a definition, declaration, typeDefinition and implementation
        answer a Location list even when the client announces linkSupport.
--lint-file
        the diagnostics of a document need its file on disk, as the R
        languageserver's (lintr) do: the server publishes for every document
        it holds (also one --exts keeps it from reading), and for a file: URI
        whose file does not exist the one diagnostic is a failure at 0:0
        ("Failed to run diagnostics: ... No such file or directory", no code).

What it does:
- initialize / shutdown / exit.
- textDocument/didOpen, didChange, didSave, didClose. didChange applies Full
  changes (no range: the text replaces the document) and range changes with
  UTF-16 positions, in order, as the protocol says; the position of a range
  change that lies past the end of the document is an error, logged as
  {"error": ...} on that message and answered by a dropped change, so a spec
  sees a change that does not apply.
- notebookDocument/didOpen, didChange, didSave, didClose are logged and
  applied the way a notebook server holds them: the cell list of each notebook
  (array changes replace a slice of it, with didOpen and didClose of the cell
  documents) and the text of each cell document (full text, or range changes
  in UTF-16 positions, at the version the change names). A change for a
  notebook or a cell document that is not open is an error, logged as
  {"error": ...} on that message and answered by a dropped change.
- fake/state (request): {"name", "documents": {uri: {"version", "text",
  "languageId", "saved"}}, "notebooks": {uri: <the didOpen params>},
  "cells": {cell uri: {"version", "text", "languageId"}}, "nb": {notebook uri:
  {"version", "cells": [{"kind", "document"}], "saves": n}}}.
- fake/publish (request): {"uri", "diagnostics"} is pushed as
  textDocument/publishDiagnostics, answered with null.
- fake/setpull (request): {"items"} makes every textDocument/diagnostic pull
  answer exactly these items from then on (null: back to the ERR rows). With
  "uri" it is the answer for that document only; with "fail": true a pull of
  that "uri" is answered by an error (code -32603) from then on.
- After each open or change the server publishes one diagnostic (code
  "fakeERR", source NAME) on every row holding the word ERR, and a
  textDocument/diagnostic pull answers the same items when the capabilities
  hold diagnosticProvider. A cell document is the same, except that a server
  with diagnosticProvider does not push for it (it is pulled, as the real
  servers do) unless it was started with --push, a pull of a cell answers {"kind": "full", "resultId", "items"}
  and {"kind": "unchanged", "resultId"} when previousResultId is the id of
  its last answer and its items did not change since, and a closed cell is
  published empty.
- fake/publishdup (request, --twin-doubles) {"uri": the `.R` name}: the server pushes, for the
  twin of that name, the same diagnostic twice, the related location of one naming the `.R`
  name and of the other the twin, answers null.
- fake/state with {"hex": true}: the same, with each document URI as the
  hex of its UTF-8 bytes, so a client that translates document names in
  answers leaves the keys as the server holds them.
- Language requests about a document it reads (a text document or a cell
  document; each answer names the document's URI, so a spec sees which name an answer carries):
  textDocument/hover {"contents": {"kind": "markdown", "value": "`WORD`
  defined on row N of URI (file PATH)"}}, PATH the file path of URI; textDocument/definition [Location] and
  textDocument/declaration [LocationLink] of the first row that defines
  WORD (`function WORD`, `WORD =`, `WORD(`); textDocument/references every
  occurrence of WORD; textDocument/rename a WorkspaceEdit over every
  occurrence (`changes`, or `documentChanges` when the new name starts with
  "dc_"); textDocument/completion one item per defined name, with
  `data` {"uri": URI, "note": "from URI"}; completionItem/resolve the item
  with "detail" "resolved <data.uri> <data.note>". WORD is the identifier at
  the position.
- fake/refresh (request): the server sends workspace/diagnostic/refresh,
  answers null.
- fake/pushcells (request): from then on the server pushes the diagnostics
  of a cell document as --push makes it, starting with every open cell
  document now (a server whose first push comes after the client's first
  pull answer), answers null.
- fake/pushonpull (request) {"delay_ms"}: the next pull of a cell document
  first makes the server push as fake/pushcells does, then waits delay_ms
  and answers (the first push arrives while the client's pull is out),
  answers null.
- fake/delay (request) {"ms", "method"?}: the next textDocument/* language
  request (with "method", the next request of that method) waits ms before
  it is answered, answers null.
- fake/applyedit (request) {"uri", "text"}: the server sends
  workspace/applyEdit inserting "text" at row 0, column 0 of "uri", answers
  null.
- Published diagnostics carry relatedInformation pointing at their own row.
- Language requests about a CELL document (the notebook mode of T4) are
  answered by `cell_answer`, deterministically. WORD is the identifier at the
  request's position, L:C the position, A..B the columns of WORD on row L,
  OWN the request's cell URI, FIRST the URI of the first cell of OWN's
  notebook, OTHER `file:///elsewhere/other.py`. Every answer names the cell
  and the position it was asked for, so a spec sees what the server got:
    hover            contents "`WORD` defined on row N of OWN (file PATH)
                     asked at L:C", range L:A-B
    completion       one item per defined name of the cell. The form follows
                     the request's extra field `fakeForm`: "edit" (default)
                     textEdit L:A-C, "insertreplace" textEdit with insert
                     L:A-C and replace L:A-B, "defaults" itemDefaults.editRange
                     L:A-B, "defaults_ir" editRange {insert, replace}; every
                     item has additionalTextEdits [0:0-0:0 "# via LABEL\n"]
    completionItem/resolve  the item, detail "resolved <data.uri> <data.note>
                     got textEdit row R" (R the row of the textEdit it was
                     sent, 0 when none), additionalTextEdits [0:0-0:0
                     "# resolved LABEL\n"] when its data names a cell
    signatureHelp    one signature naming WORD, OWN and L:C
    definition       [Location OWN L:A-B, Location FIRST 0:0-0:1, Location
                     OTHER 3:0-3:5]
    declaration      [LocationLink for the same three, originSelectionRange
                     L:A-B]
    typeDefinition   one Location OWN L:A-B (not in a list)
    implementation   [LocationLink OWN, LocationLink FIRST]
    references       Location of every occurrence of WORD in OWN, then FIRST
                     0:0-0:1 and OTHER 3:0-3:5
    documentHighlight every occurrence of WORD in OWN (a server that answers
                     for the cell alone), kind 3 for `WORD = ...`, 1 for the
                     name of a def, a class or an import, 2 for any other
    prepareRename    {range L:A-B, placeholder WORD}
    rename           a WorkspaceEdit over every occurrence of WORD in OWN and
                     one edit 0:0-0:1 in FIRST (`changes`; with newName
                     "dc_..." `documentChanges` with a TextDocumentEdit per
                     cell and a CreateFile of OTHER)
    codeAction       [quickfix "fix R0:C0-R1:C1 diags=N" with an edit (OWN at
                     the range start, FIRST at 0:0) and the request's
                     diagnostics, a refactor with no edit (data names OWN),
                     a command fake.apply]
    codeAction/resolve  the action with title + " (resolved diags=N)" and an
                     edit in the cell data names and in the first cell
    documentSymbol   a symbol per `def ` row; DocumentSymbol with one child,
                     or SymbolInformation when the request's `fakeForm` is
                     "info", or, for "wide", the symbols of every cell of the
                     notebook in notebook order, each range in the rows of the
                     cell that defines it (what ty answers for any cell), and
                     for "wideinfo" those as SymbolInformation naming each
                     one's own cell
    semanticTokens/full  a token (length 2, type 0) per whole-word `np`, resultId
    semanticTokens/range the same inside the request's rows
    inlayHint        a hint per row holding `=` inside the request's rows: label
                     parts with a location in OWN, textEdits, position at the
                     row's end
    inlayHint/resolve the hint with tooltip "resolved row R" (R the row it
                     was sent)
  With --ty the server answers documentSymbol, definition, documentHighlight
  and references about a cell the way ty 0.0.104 does (`ty_symbols`):
    documentSymbol   for any cell, the symbols of every cell of the notebook
                     in notebook order, each in the rows of its own cell and
                     nothing naming the cell: a Variable per top-level
                     `NAME = ...` or `NAME: T = ...` row (selection the name,
                     range the row), a Function per top-level `def NAME(`
                     (range the def row to the end of its indented body), a
                     Class per top-level `class NAME` with a Method child per
                     `def` one indent in
    definition       a LocationLink to every one of those symbols named WORD,
                     in every cell, in notebook order (targetSelectionRange
                     the name, targetRange the name too, as ty gives for a
                     loop or tuple target); [] for a WORD no cell binds
    documentHighlight for any cell, every occurrence of WORD in every cell of
                     the notebook outside comments and strings (attributes
                     only for an attribute), in notebook order, each range in
                     the rows of its own cell and nothing naming the cell,
                     with the kinds of the plain answer
    references       the same occurrences as Locations naming each one's
                     cell; without context.includeDeclaration the first one
                     that binds (kind 1 or 3) is left out
- With --other, --disk and --norename-nb the language requests below are
  answered by one small model of Python scoping instead of the plain answers
  (`sem_answer`; --edits, --ty and the answers above keep their own for what
  these flags do not name). Its scopes are: each text document (mod.py, a
  notebook's code view in text mode) alone, the cells of each notebook the
  server holds in notebook order as one scope, and with --disk each notebook
  file of the workspace folders as one scope of `<file URI>#<n>` documents. A
  name resolves to the last row at or before it in its scope that binds it
  (`def NAME`, `class NAME`, `NAME = ...`, `import NAME`, `from M import
  NAME`); an import of a name that a text document called M defines resolves
  to that definition. Every answer is about the declaration the name at the
  request's position resolves to:
    references, definition, typeDefinition   Locations of every occurrence of
                     the name (whole word) that resolves to that declaration,
                     in every scope, in scope order (references without
                     context.includeDeclaration leaves out the declaration);
                     two requests about names of one declaration therefore give
                     equal lists, and about names of two declarations different
                     ones
    declaration, implementation   the same as LocationLinks
    rename           a WorkspaceEdit (`changes`, or `documentChanges` when the
                     new name starts with "dc_") over those occurrences, each
                     in its own document; --norename-nb leaves out the
                     notebook's
    workspace/symbol  a SymbolInformation per `def NAME` row of every document
                     and cell the server holds, and of every cell that was
                     closed (its last text: a server's stale index), whose name
                     contains the query; workspaceSymbol/resolve answers the
                     symbol with location.range from its data.range
    textDocument/codeAction  (--other) two actions about any document: "fake:
                     cell edit" whose edit inserts the row "# other" above row 0
                     of the first cell of the first open notebook, and "fake:
                     cell resolve" that carries only data {"uri": that cell};
                     codeAction/resolve gives it the same edit
  A request about a document the server does not hold is answered null.
- With --twin-doubles, the language requests below, about any document the server holds,
  are answered by `twin_answer`. The server holds a "pair" when it was sent a document
  `X.ipynb.R` and the document `X.ipynb` (the code view and its twin); a pair is one
  place with two names (names[0] the `.R` one, names[1] the twin), any other document
  is one place with one name. WORD is the identifier at the request's position and
  a definition row is a row `WORD <- ...` or `WORD = ...` (stripped). The answers name
  every place of a pair under both names, `.R` names first, then twins, then single
  documents; the shape follows the capabilities of the client's initialize (a
  LocationLink answer when textDocument.<method>.linkSupport is true, a
  `documentChanges` edit when workspace.workspaceEdit.documentChanges is true, else
  `changes` with both names as keys, Location[] otherwise):
    references       a Location of every occurrence of WORD in every place
    definition, declaration, typeDefinition, implementation
                     the first place holding a definition row of WORD (the asked
                     document's own place first): its location, under both names when
                     the request was about a `.ipynb.R` document and under the twin
                     name only when it was about any other document (mod.R); [] when no
                     place defines WORD
    rename           a WorkspaceEdit over every occurrence of WORD in every place (a
                     TextDocumentEdit per name, version the document's, or `changes`)
    textDocument/codeAction
                     two actions: "fake twin: edit" with the edit inserting the row
                     "# fixed" above the row of range.start in every name of the asked
                     place, "fake twin: resolve" with only `data` {uri, row}; and two
                     that carry only the command fake.apply (arguments [uri, row, shape],
                     shape "changes" or "documentChanges"): "fake twin: command changes"
                     and "fake twin: command documentChanges"
    codeAction/resolve  the action with that edit when it has data.uri
    workspace/executeCommand fake.apply: workspace/applyEdit of that edit, in the shape
                     the arguments name (the client's shape when none); fake.show:
                     window/showDocument of arguments[0]
    workspace/symbol a SymbolInformation per definition row whose name contains the query,
                     one per name of its place (data {uri, row} on each when the
                     request's extra field fakeForm is "ws": a WorkspaceSymbol)
    textDocument/prepareCallHierarchy
                     [item] of the definition row of WORD (name WORD, kind 12, uri the
                     first name of its place, data {definition})
    callHierarchy/incomingCalls
                     for every row `NAME(` calling the item's name in every place, one
                     {from, fromRanges} per name of its place; from.name is the name
                     assigned on that row
    callHierarchy/outgoingCalls
                     for every call `NAME(` on the item's row, of a name some place
                     defines, one {to, fromRanges} per name of the defining place
    completion, hover, signatureHelp, documentHighlight, documentSymbol, documentLink
                     one answer for the asked document naming no other (the answers a
                     server that does not double gives)
- With --edits (the edit applies to the document `uri` of the request):
    textDocument/rename      a WorkspaceEdit (`changes`, or `documentChanges` with a
                             TextDocumentEdit per document when the new name
                             starts with "dc_") holding every whole-word
                             occurrence of the word at the position, in EVERY
                             document the server holds (text documents and cell
                             documents), as the new name
    textDocument/codeAction  three actions, whose edit is one insert of the
                             row "# fixed" above the asked row (the row of
                             range.start) of `uri`:
                               "fake: edit"     carries `edit`
                               "fake: resolve"  carries only `data`
                                                {"uri", "row"}; the edit comes
                                                with codeAction/resolve
                               "fake: command"  carries only the command
                                                fake.apply, arguments [uri,
                                                row]
    codeAction/resolve       the action with its `edit` (the insert of
                             "# fixed" above `data.row` of `data.uri`) when it
                             has `data`, any other action as it was sent (what
                             Neovim asks for every action that does not carry
                             both an edit and a command)
    workspace/executeCommand fake.apply (arguments [uri, row]): the server sends
                             workspace/applyEdit with that same insert (this
                             replaces the two-cell form below), fake.applydc
                             the same as `documentChanges` (a TextDocumentEdit
                             with the document's version)
    textDocument/formatting  one edit: the row "# formatted" inserted at row 0
    textDocument/rangeFormatting  one edit: the row "# formatted" inserted at the
                             first row of the range
    textDocument/rangesFormatting  one such edit for each range of `ranges`
    textDocument/documentColor  one color (red 1, green 0, blue 0) for every
                             "#ff0000" in the document
    textDocument/colorPresentation  one presentation, label "#00ff00", whose
                             textEdit replaces the asked range with it
    textDocument/willSaveWaitUntil  (--willsave) one edit: the row
                             "# willsave" inserted at row 0
  With --whole-doc, for a text document: rename, formatting, rangeFormatting, the
  `edit` of the "fake: edit" and (resolved) "fake: resolve" actions and the
  applyEdit of fake.apply and fake.applydc are the one whole-document edit above,
  never an insert of "# fixed" or "# formatted".
  A request about a document the server does not hold is answered null.
- workspace/executeCommand: `fake.apply` (arguments [cell URI]) makes the server
  send workspace/applyEdit (an edit at 0:0 of that cell and of its notebook's
  first cell, as `changes`), `fake.applydc` the same as `documentChanges` (a
  TextDocumentEdit with the cell's version for each), `fake.show`
  window/showDocument (the cell, selection row 1), each answered null.
- Every other request is answered null.
"""
import json
import os
import re
import queue
import sys
import threading
import time
from urllib.parse import quote, unquote, urlparse


def parse_args(argv):
    opts = {"log": None, "caps": None, "name": "fake", "exts": None, "push": False, "ty": False,
            "edits": False, "willsave": False, "other": False, "disk": False, "norename_nb": False,
            "workspace_diags": False, "lint_file": False, "twin_doubles": False, "script": None, "rest": [],
            "init_delay": None, "whole_doc": False, "autoimport": False, "autoimport_after": None, "fixall": False,
            "save": False, "answer_delay": None, "rows": False, "rows_plain": False,
            "whole_doc_keep": False, "fmt_black": False, "fmt_dropc": False, "action_dc": False,
            "fixall_cells": False, "autoimport_resolve": False, "strict_resolve": False, "publish_debounce": None,
            "pull_ids": False, "exit_delay": None}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--":
            # what follows is the command line of the program this stands in for
            opts["rest"] = argv[i + 1:]
            break
        if a in ("--log", "--caps", "--name", "--exts", "--init-delay", "--autoimport-after", "--answer-delay",
                 "--publish-debounce", "--exit-delay") and i + 1 < len(argv):
            opts[a[2:].replace("-", "_")] = argv[i + 1]
            i += 2
        elif a == "-e" and i + 1 < len(argv):
            opts["script"] = argv[i + 1]
            i += 2
        elif a in ("--push", "--ty", "--edits", "--willsave", "--other", "--disk", "--norename-nb",
                   "--workspace-diags", "--lint-file", "--twin-doubles", "--whole-doc", "--autoimport", "--fixall", "--save",
                   "--rows", "--rows-plain", "--whole-doc-keep", "--fmt-black", "--fmt-dropc", "--action-dc",
                   "--fixall-cells", "--autoimport-resolve", "--strict-resolve", "--pull-ids"):
            opts[a[2:].replace("-", "_")] = True
            i += 1
        else:
            i += 1
    return opts


OPTS = parse_args(sys.argv[1:])
if OPTS["autoimport_after"] is not None:
    OPTS["autoimport"] = True
NAME = OPTS["name"]
CAPS = {"textDocumentSync": {"openClose": True, "change": 1}}
if OPTS["caps"]:
    CAPS = json.loads(OPTS["caps"])

EXTS = [e.lower() for e in OPTS["exts"].split(",")] if OPTS["exts"] else None
DOCS = {}
CLIENT_CAPS = {}
NOTEBOOKS = {}
NBSTATE = {}
CELLS = {}
GONE = {}
ROOTS = []
PUBLISHED_DISK = set()
NEXT_ID = [0]
PULL_ITEMS = [None]
PULL_BY_URI = {}
PULL_FAIL = set()
PUSH_ON_PULL = [None]
DELAY_NEXT = [None]
RESULT_IDS = {}
SEQ = [0]
LOG = open(OPTS["log"], "a", buffering=1, encoding="utf-8") if OPTS["log"] else None


# (the delayed answers of --answer-delay are sent from a thread of their own)
IO_LOCK = threading.RLock()


def log(direction, msg, **extra):
    if LOG is None:
        return
    with IO_LOCK:
        SEQ[0] += 1
        rec = {"seq": SEQ[0], "dir": direction, "msg": msg}
        rec.update(extra)
        LOG.write(json.dumps(rec, ensure_ascii=False) + "\n")


if LOG is not None:
    LOG.write(json.dumps({
        "seq": 0,
        "name": NAME,
        "argv": sys.argv[1:],
        "cwd": os.getcwd(),
        "env": {k: os.environ.get(k) for k in ("JULIA_PROJECT", "JULIA_LOAD_PATH", "R_LIBS", "PATH")},
    }) + "\n")


class RpcError(Exception):
    def __init__(self, code, message):
        Exception.__init__(self, message)
        self.code = code
        self.message = message


def send(msg):
    body = json.dumps(msg, ensure_ascii=False).encode("utf-8")
    with IO_LOCK:
        log("out", msg)
        sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        sys.stdout.buffer.flush()


def read_message():
    headers = {}
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        k, _, v = line.decode("ascii", "replace").partition(":")
        headers[k.strip().lower()] = v.strip()
    n = int(headers.get("content-length", "0"))
    body = b""
    while len(body) < n:
        chunk = sys.stdin.buffer.read(n - len(body))
        if not chunk:
            return None
        body += chunk
    return json.loads(body.decode("utf-8"))


def u16_len(s):
    return sum(2 if ord(c) > 0xFFFF else 1 for c in s)


def u16_to_index(line, units):
    """Index into `line` of the character `units` UTF-16 code units in
    (clamped to the line's end, as the protocol says)."""
    n = 0
    for i, c in enumerate(line):
        if n >= units:
            return i
        n += 2 if ord(c) > 0xFFFF else 1
    return len(line)


def offset_of(lines, pos):
    """Character offset in "\n".join(lines) of an LSP position, or None when
    the line lies past the document."""
    ln = pos["line"]
    if ln < 0 or ln >= len(lines):
        return None
    off = sum(len(lines[i]) + 1 for i in range(ln))
    return off + u16_to_index(lines[ln], pos["character"])


def apply_change(text, change):
    if "range" not in change or change["range"] is None:
        return change["text"], None
    lines = text.split("\n")
    a = offset_of(lines, change["range"]["start"])
    b = offset_of(lines, change["range"]["end"])
    if a is None or b is None or b < a:
        return text, "range outside the document: %s" % json.dumps(change["range"])
    return text[:a] + change["text"] + text[b:], None


def reads(uri, doc=None):
    """Whether the server reads the document `uri` (see --exts)."""
    if EXTS is None:
        return True
    if uri.startswith("file:"):
        path = uri.split("?", 1)[0].split("#", 1)[0].lower()
        return any(path.endswith(e) for e in EXTS)
    return bool(doc) and doc.get("languageId") == "julia"


def err_items(text, uri=None):
    items = []
    for row, line in enumerate(text.split("\n")):
        col = line.find("ERR")
        if col >= 0:
            rng = {
                "start": {"line": row, "character": u16_len(line[:col])},
                "end": {"line": row, "character": u16_len(line[:col]) + 3},
            }
            item = {
                "range": rng,
                "severity": 1,
                "code": "fakeERR",
                "source": NAME,
                "message": "ERR on row %d" % row,
            }
            if uri is not None:
                item["relatedInformation"] = [{"location": {"uri": uri, "range": rng}, "message": "here"}]
            items.append(item)
    return items


IDENT = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_!"


def word_at(text, pos):
    lines = text.split("\n")
    ln = pos["line"]
    if ln < 0 or ln >= len(lines):
        return None
    line = lines[ln]
    i = u16_to_index(line, pos["character"])
    a = i
    while a > 0 and line[a - 1] in IDENT:
        a -= 1
    b = i
    while b < len(line) and line[b] in IDENT:
        b += 1
    return line[a:b] or None


def occurrences(text, word):
    """(row, start, end) of every whole-word `word`, UTF-16 columns."""
    out = []
    for row, line in enumerate(text.split("\n")):
        start = 0
        while True:
            col = line.find(word, start)
            if col < 0:
                break
            end = col + len(word)
            if (col == 0 or line[col - 1] not in IDENT) and (end >= len(line) or line[end] not in IDENT):
                out.append((row, u16_len(line[:col]), u16_len(line[:col]) + u16_len(word)))
            start = end
    return out


def definition_row(text, word):
    for row, line in enumerate(text.split("\n")):
        t = line.strip()
        if t.startswith("function " + word) or t.startswith(word + " =") or t.startswith(word + "("):
            return row
    return None


def rng(row, a, b):
    return {"start": {"line": row, "character": a}, "end": {"line": row, "character": b}}


def language_answer(method, params):
    """The answer to a language request, or None."""
    td = params.get("textDocument") or {}
    uri = td.get("uri")
    doc = DOCS.get(uri) or CELLS.get(uri)
    data = params.get("data")
    data_uri = data.get("uri") if isinstance(data, dict) else None
    if uri in CELLS or (method in ("completionItem/resolve", "codeAction/resolve", "inlayHint/resolve")
                        and data_uri in CELLS):
        cell_uri = uri if uri in CELLS else data_uri
        ans = cell_answer(method, params, cell_uri, CELLS[cell_uri])
        if ans is not NO_ANSWER:
            return ans
    if method == "completionItem/resolve":
        item = dict(params)
        data = item.get("data") or {}
        item["detail"] = "resolved %s %s" % (data.get("uri"), data.get("note"))
        return item
    if doc is None or not reads(uri, doc):
        return None
    text = doc["text"]
    if method == "textDocument/completion":
        items = []
        for line in text.split("\n"):
            t = line.strip()
            for prefix in ("function ",):
                if t.startswith(prefix):
                    name = t[len(prefix):].split("(")[0].strip()
                    if name:
                        items.append({"label": name, "data": {"uri": uri, "note": "from " + uri}})
            if " = " in t and t.split(" = ")[0].strip().replace("_", "a").isalnum():
                items.append({"label": t.split(" = ")[0].strip(), "data": {"uri": uri, "note": "from " + uri}})
        return {"isIncomplete": False, "items": items}
    word = word_at(text, params.get("position") or {"line": -1, "character": 0})
    if not word:
        return None
    drow = definition_row(text, word)
    if method == "textDocument/hover":
        path = unquote(urlparse(uri).path) if uri.startswith("file:") else uri
        return {"contents": {"kind": "markdown",
                             "value": "`%s` defined on row %s of %s (file %s)" % (word, drow, uri, path)}}
    if method == "textDocument/definition":
        if drow is None:
            return []
        col = text.split("\n")[drow].find(word)
        return [{"uri": uri, "range": rng(drow, col, col + u16_len(word))}]
    if method == "textDocument/declaration":
        if drow is None:
            return []
        col = text.split("\n")[drow].find(word)
        r = rng(drow, col, col + u16_len(word))
        return [{"targetUri": uri, "targetRange": r, "targetSelectionRange": r}]
    if method == "textDocument/references":
        return [{"uri": uri, "range": rng(row, a, b)} for row, a, b in occurrences(text, word)]
    if method == "textDocument/rename":
        new = params.get("newName", "")
        edits = [{"range": rng(row, a, b), "newText": new} for row, a, b in occurrences(text, word)]
        if new.startswith("dc_"):
            return {"documentChanges": [{"textDocument": {"uri": uri, "version": doc["version"]}, "edits": edits}]}
        return {"changes": {uri: edits}}
    return None


def held_text(uri):
    """The text of the document `uri` the server holds (a text document or a cell document), or None."""
    doc = DOCS.get(uri) or CELLS.get(uri)
    return doc["text"] if doc is not None else None


def fixed_edit(uri, row, dc=False):
    """The WorkspaceEdit of the --edits actions: the row "# fixed" inserted above `row` of `uri` (with `dc`, as
    `documentChanges` carrying the version the server holds for the document)."""
    edit = {"range": rng(row, 0, 0), "newText": "# fixed\n"}
    if dc:
        doc = DOCS.get(uri) or CELLS.get(uri) or {}
        return {"documentChanges": [{"textDocument": {"uri": uri, "version": doc.get("version")}, "edits": [edit]}]}
    return {"changes": {uri: [edit]}}


def whole_range(text):
    """The range of a whole document, from 0:0 to the row after its last row (what pylsp answers)."""
    lines = text.split("\n")
    return {"start": {"line": 0, "character": 0},
            "end": {"line": len(lines) - 1, "character": u16_len(lines[-1])}}


_NAME_EQ = re.compile(r"^(\s*[A-Za-z_][A-Za-z0-9_]*)=([^=].*)$")


def whole_doc_text(text, keep=False):
    """The document `text` as the --whole-doc formatter writes it (with `keep`, every row kept: --whole-doc-keep)."""
    body = text[:-1] if text.endswith("\n") else text
    rows = body.split("\n") if text else []
    out = []
    for r in rows:
        m = _NAME_EQ.match(r)
        if m:
            r = m.group(1) + " = " + m.group(2)
        m = re.match(r"^((?:  )+)", r)
        if m:
            r = "    " * (len(m.group(1)) // 2) + r[len(m.group(1)):]
        out.append(r)
    if keep:
        return "\n".join(out) + "\n" if out else ""
    # the last group of non-blank rows, and the blank run directly above it
    last_start = None
    for i, r in enumerate(out):
        if r.strip() and (i == 0 or not out[i - 1].strip()):
            last_start = i
    runs = []  # [start, end) of every run of blank rows
    i = 0
    while i < len(out):
        if not out[i].strip():
            j = i
            while j < len(out) and not out[j].strip():
                j += 1
            runs.append((i, j))
            i = j
        else:
            i += 1
    drop = set()
    for a, b in runs:
        if b - a >= 2 and b != last_start:
            drop.add(a)
    out = [r for i, r in enumerate(out) if i not in drop]
    if last_start is not None and last_start > 0:
        # the run above the last group lost no row: add one at its top
        k = last_start - len([d for d in drop if d < last_start])
        out.insert(k, "")
    return "\n".join(out) + "\n" if out else ""


def whole_doc_rename(text, word, new):
    pat = re.compile(r"(?<![A-Za-z0-9_!])" + re.escape(word) + r"(?![A-Za-z0-9_!])")
    body = text[:-1] if text.endswith("\n") else text
    rows = [pat.sub(new, r) for r in body.split("\n")] if text else []
    return "\n".join(rows) + "\n" if rows else ""


def whole_doc_edit(uri, keep=False):
    """The one whole-document TextEdit of --whole-doc formatting for the text document `uri`."""
    text = DOCS[uri]["text"]
    return {"range": whole_range(text), "newText": whole_doc_text(text, keep)}


def whole_doc_workspace_edit(uri, dc=False):
    keep = OPTS["whole_doc_keep"]
    if dc:
        return {"documentChanges": [{"textDocument": {"uri": uri, "version": DOCS[uri]["version"]},
                                     "edits": [whole_doc_edit(uri, keep)]}]}
    return {"changes": {uri: [whole_doc_edit(uri, keep)]}}


def fmt_black_rows(rows, dropc=False):
    """The rows `rows` as --fmt-black writes them (see the header)."""
    out = []
    for r in rows:
        r = r.rstrip(" ")
        m = _NAME_EQ.match(r)
        if m:
            r = m.group(1) + " = " + m.group(2)
        m = re.match(r"^((?:  )+)", r)
        if m:
            r = "    " * (len(m.group(1)) // 2) + r[len(m.group(1)):]
        r = re.sub(r"\( +", "(", r)
        r = re.sub(r" +\)", ")", r)
        if dropc and r.lstrip().startswith("#"):
            continue
        out.append(r)
    while out and not out[0].strip():
        out.pop(0)
    while out and not out[-1].strip():
        out.pop()
    capped = []
    run = 0
    for r in out:
        run = run + 1 if not r.strip() else 0
        if run <= 2:
            capped.append(r)
    out = capped
    # two blank rows before a def or a class, above the comment rows directly above it
    res = []
    i = 0
    n = len(out)
    first = next((k for k, r in enumerate(out) if r.strip()), None)
    while i < n:
        r = out[i]
        if r.startswith("def ") or r.startswith("class "):
            if i != first:
                c = len(res)
                while c > 0 and res[c - 1].lstrip().startswith("#"):
                    c -= 1
                while c > 0 and not res[c - 1].strip():
                    c -= 1
                    res.pop(c)
                res[c:c] = ["", ""] if c > 0 else []
        res.append(r)
        i += 1
    out = res
    # a blank row after the last row of a run of imports
    res = []
    for i, r in enumerate(out):
        res.append(r)
        if (r.startswith("import ") or r.startswith("from ")) and i + 1 < len(out):
            nxt = out[i + 1]
            if nxt.strip() and not (nxt.startswith("import ") or nxt.startswith("from ") or nxt.lstrip().startswith("#")):
                res.append("")
    return res


def fmt_black_edits(method, params, uri):
    """The edits of --fmt-black for formatting, rangeFormatting or rangesFormatting of the document `uri`."""
    text = DOCS[uri]["text"]
    body = text[:-1] if text.endswith("\n") else text
    rows = body.split("\n") if text else []
    dropc = OPTS["fmt_dropc"]
    if method == "textDocument/formatting":
        new = fmt_black_rows(rows, dropc)
        return [{"range": whole_range(text), "newText": "".join(r + "\n" for r in new)}]
    ranges = [params.get("range")] if method == "textDocument/rangeFormatting" else (params.get("ranges") or [])
    out = []
    for rg in ranges:
        if not isinstance(rg, dict):
            continue
        a = max(0, min((rg.get("start") or {}).get("line", 0), len(rows) - 1))
        b = max(a, min((rg.get("end") or {}).get("line", 0), len(rows) - 1))
        new = fmt_black_rows(rows[a:b + 1], dropc)
        out.append({"range": {"start": {"line": a, "character": 0}, "end": {"line": b + 1, "character": 0}},
                    "newText": "".join(r + "\n" for r in new)})
    return out


def autoimport_row():
    """The row the --autoimport completion inserts its import at."""
    return int(OPTS["autoimport_after"]) if OPTS["autoimport_after"] is not None else 0


_FIX_DROP = re.compile(r"^\s*import (os|re)\s*$")


def fixall_rows(rows):
    """The rows of a cell as the --fixall fix writes them."""
    out = []
    for r in rows:
        if _FIX_DROP.match(r):
            continue
        m = _NAME_EQ.match(r)
        out.append(m.group(1) + " = " + m.group(2) if m else r)
    return out


def fixall_edit(uri):
    """The one TextEdit of the --fixall fix of cell document `uri`, or None when the fix changes nothing."""
    doc = CELLS.get(uri)
    if doc is None:
        return None
    rows = doc["text"].split("\n")
    new = fixall_rows(rows)
    if new == rows:
        return None
    keep = 0  # the last rows the fix leaves as they are
    while keep < len(rows) and keep < len(new) and rows[-1 - keep] == new[-1 - keep]:
        keep += 1
    end = len(rows) - keep
    part = new[:len(new) - keep]
    if end < len(rows):
        return {"range": {"start": {"line": 0, "character": 0}, "end": {"line": end, "character": 0}},
                "newText": "".join(r + "\n" for r in part)}
    return {"range": {"start": {"line": 0, "character": 0},
                      "end": {"line": len(rows) - 1, "character": u16_len(rows[-1])}},
            "newText": "\n".join(part)}


def fixall_workspace_edit(uri, dc=False):
    """The WorkspaceEdit of fake.fixall: the fix of every cell of notebook `uri` (or of cell `uri`) that changes."""
    cells = [uri]
    if uri in NBSTATE:
        cells = [c.get("document") for c in NBSTATE[uri].get("cells", [])]
    per = [(c, fixall_edit(c)) for c in cells]
    per = [(c, e) for c, e in per if e is not None]
    if dc:
        return {"documentChanges": [{"textDocument": {"uri": c, "version": CELLS[c]["version"]}, "edits": [e]}
                                    for c, e in per]}
    return {"changes": {c: [e] for c, e in per}}


def edits_answer(method, params):
    """The answers of --edits, or NO_ANSWER."""
    td = params.get("textDocument") or {}
    uri = td.get("uri")
    if OPTS["fmt_black"] and uri in DOCS and method in (
            "textDocument/formatting", "textDocument/rangeFormatting", "textDocument/rangesFormatting"):
        return fmt_black_edits(method, params, uri)
    if OPTS["whole_doc"] and uri in DOCS:
        if method == "textDocument/rename":
            text = DOCS[uri]["text"]
            word = word_at(text, params.get("position") or {"line": -1, "character": 0})
            if not word:
                return None
            new = params.get("newName", "")
            edit = {"range": whole_range(text), "newText": whole_doc_rename(text, word, new)}
            if new.startswith("dc_"):
                return {"documentChanges": [{"textDocument": {"uri": uri, "version": DOCS[uri]["version"]},
                                             "edits": [edit]}]}
            return {"changes": {uri: [edit]}}
        if method in ("textDocument/formatting", "textDocument/rangeFormatting", "textDocument/willSaveWaitUntil"):
            if method == "textDocument/willSaveWaitUntil" and not OPTS["willsave"]:
                return NO_ANSWER
            return [whole_doc_edit(uri, OPTS["whole_doc_keep"] and method == "textDocument/willSaveWaitUntil")]
        if method == "textDocument/codeAction":
            row = (params.get("range") or {}).get("start", {}).get("line", 0)
            return [
                {"title": "fake: edit", "kind": "quickfix", "edit": whole_doc_workspace_edit(uri, OPTS["action_dc"])},
                {"title": "fake: resolve", "kind": "quickfix", "data": {"uri": uri, "row": row}},
                {"title": "fake: command", "kind": "quickfix",
                 "command": {"title": "fake: command", "command": "fake.apply", "arguments": [uri, row]}},
            ]
    if OPTS["whole_doc"] and method == "codeAction/resolve":
        data = params.get("data")
        if isinstance(data, dict) and data.get("uri") in DOCS:
            out = dict(params)
            out["edit"] = whole_doc_workspace_edit(data["uri"], OPTS["action_dc"])
            return out
    if OPTS["autoimport"] and OPTS["autoimport_resolve"] and method == "completionItem/resolve":
        data = params.get("data")
        if isinstance(data, dict) and data.get("autoimport"):
            out = dict(params)
            out["additionalTextEdits"] = [{"range": rng(autoimport_row(), 0, 0), "newText": "import os\n"}]
            return out
    if OPTS["autoimport"] and method == "textDocument/completion" and held_text(uri) is not None:
        item = {"label": "os", "kind": 9, "insertText": "os", "detail": "import os"}
        if OPTS["autoimport_resolve"]:
            item["data"] = {"uri": uri, "autoimport": True}
        else:
            item["additionalTextEdits"] = [{"range": rng(autoimport_row(), 0, 0), "newText": "import os\n"}]
        if OPTS["strict_resolve"]:
            # (the word at the asked position replaced with the item's, as pyright's items do)
            pos = params.get("position") or {"line": 0, "character": 0}
            line = (held_text(uri).split("\n") + [""])[pos["line"]]
            word = re.search(r"[A-Za-z_0-9]*$", line[:pos["character"]]).group(0)
            item["textEdit"] = {"range": rng(pos["line"], pos["character"] - len(word), pos["character"]), "newText": "os"}
        return {"isIncomplete": False, "items": [item]}
    if method == "textDocument/rename":
        text = held_text(uri)
        word = word_at(text, params.get("position") or {"line": -1, "character": 0}) if text is not None else None
        if not word:
            return None
        new = params.get("newName", "")
        changes = {}
        for u in list(DOCS) + list(CELLS):
            edits = [{"range": rng(row, a, b), "newText": new} for row, a, b in occurrences(held_text(u), word)]
            if edits:
                changes[u] = edits
        if new.startswith("dc_"):
            return {"documentChanges": [
                {"textDocument": {"uri": u, "version": (DOCS.get(u) or CELLS.get(u) or {}).get("version")}, "edits": e}
                for u, e in changes.items()]}
        return {"changes": changes}
    if method == "textDocument/codeAction":
        if held_text(uri) is None:
            return None
        row = (params.get("range") or {}).get("start", {}).get("line", 0)
        acts = [
            {"title": "fake: edit", "kind": "quickfix", "edit": fixed_edit(uri, row, OPTS["action_dc"])},
            {"title": "fake: resolve", "kind": "quickfix", "data": {"uri": uri, "row": row}},
            {"title": "fake: command", "kind": "quickfix",
             "command": {"title": "fake: command", "command": "fake.apply", "arguments": [uri, row]}},
        ]
        if OPTS["strict_resolve"]:
            # (a quickfix names the diagnostic it fixes: the asked row, in the server's rows)
            acts[0]["diagnostics"] = [{"range": rng(row, 0, 1), "message": "fake: the fix of row %d" % row,
                                       "severity": 2, "source": NAME}]
        fix = fixall_edit(uri) if OPTS["fixall"] else None
        if fix is not None:
            acts.append({"title": "fake: fix all", "kind": "source.fixAll", "edit": {"changes": {uri: [fix]}}})
        if OPTS["fixall"] and OPTS["fixall_cells"] and uri in CELLS:
            nb_uri = next((n for n, st in NBSTATE.items() if any(c.get("document") == uri for c in st.get("cells", []))), None)
            if nb_uri is not None:
                acts.append({"title": "fake: fix all cells", "kind": "source.fixAll",
                             "edit": fixall_workspace_edit(nb_uri, False)})
                acts.append({"title": "fake: fix all cells dc", "kind": "source.fixAll",
                             "edit": fixall_workspace_edit(nb_uri, True)})
        return acts
    if method == "codeAction/resolve":
        data = params.get("data")
        if not isinstance(data, dict) or "uri" not in data:
            return params
        out = dict(params)
        out["edit"] = fixed_edit(data["uri"], data.get("row", 0), OPTS["action_dc"])
        return out
    if method == "textDocument/formatting":
        if held_text(uri) is None:
            return None
        return [{"range": rng(0, 0, 0), "newText": "# formatted\n"}]
    if method == "textDocument/rangeFormatting":
        if held_text(uri) is None:
            return None
        row = (params.get("range") or {}).get("start", {}).get("line", 0)
        return [{"range": rng(row, 0, 0), "newText": "# formatted\n"}]
    if method == "textDocument/rangesFormatting":
        if held_text(uri) is None:
            return None
        return [{"range": rng((r.get("start") or {}).get("line", 0), 0, 0), "newText": "# formatted\n"}
                for r in params.get("ranges") or []]
    if method == "textDocument/willSaveWaitUntil":
        if held_text(uri) is None:
            return None
        return [{"range": rng(0, 0, 0), "newText": "# willsave\n"}]
    if method == "textDocument/documentColor":
        text = held_text(uri)
        if text is None:
            return None
        red = {"red": 1, "green": 0, "blue": 0, "alpha": 1}
        out = []
        for row, line in enumerate(text.split("\n")):
            col = line.find("#ff0000")
            while col >= 0:
                out.append({"range": rng(row, u16_len(line[:col]), u16_len(line[:col]) + 7), "color": red})
                col = line.find("#ff0000", col + 7)
        return out
    if method == "textDocument/colorPresentation":
        if held_text(uri) is None:
            return None
        return [{"label": "#00ff00", "textEdit": {"range": params.get("range"), "newText": "#00ff00"}}]
    return NO_ANSWER


OTHER_FILE = "file:///elsewhere/other.py"
NO_ANSWER = object()

# ── the answers of --rows ────────────────────────────────────────────────────
#
# Every answer names the row of the first line of the asked document that holds `# MARK`, computed on the text the
# server holds when the request is read: a spec adds rows above it while the answer is in flight (--answer-delay) and
# reads what the client made of it.

ROWS_TOKENS = [None]  # the last semantic tokens result: (id, data)
ROWS_RED = {"red": 1, "green": 0, "blue": 0, "alpha": 1}


def mark_row(text):
    for row, line in enumerate(text.split("\n")):
        if "# MARK" in line:
            return row
    return None


def mark_range(text):
    row = mark_row(text)
    line = text.split("\n")[row]
    return rng(row, 0, u16_len(line))


def rows_uri(method, params):
    """The URI of the document a request of --rows is about."""
    td = params.get("textDocument") or {}
    if td.get("uri"):
        return td["uri"]
    item = params.get("item")
    if isinstance(item, dict) and item.get("uri"):
        return item["uri"]
    data = params.get("data")
    if isinstance(data, dict) and data.get("uri"):
        return data["uri"]
    if method == "workspace/symbol":
        for u, d in DOCS.items():
            if mark_row(d["text"]) is not None:
                return u
    return None


def rows_item(uri, r):
    return {"name": "mark", "kind": 12, "uri": uri, "range": r, "selectionRange": r, "data": {"uri": uri}}


def rows_tokens(text):
    row = mark_row(text)
    line = text.split("\n")[row]
    return [row, 0, u16_len(line), 0, 0]


def rows_diagnostics(text, uri=None):
    """The one diagnostic of --rows, on the row of `# MARK`, and the ones of --push's err_items."""
    out = []
    if mark_row(text) is not None:
        out.append({"range": mark_range(text), "severity": 2, "code": "fakeMARK", "source": NAME,
                    "message": "mark on row %d" % mark_row(text)})
    return out


def rows_links(method):
    """Whether the client announced linkSupport for `method` (a Location list is answered otherwise)."""
    if OPTS["rows_plain"]:
        return False
    key = method.split("/")[1]
    return bool(((CLIENT_CAPS.get("textDocument") or {}).get(key) or {}).get("linkSupport"))


def rows_answer(method, params):
    """The answer of --rows to `method`, or NO_ANSWER."""
    uri = rows_uri(method, params)
    doc = DOCS.get(uri) if uri else None
    if method == "textDocument/references" and doc is not None and mark_row(doc["text"]) is None:
        # a request about a document with no `# MARK` (a module the notebook uses): the places are in the documents that have it
        marked = [u for u, d in DOCS.items() if mark_row(d["text"]) is not None]
        return [{"uri": u, "range": mark_range(DOCS[u]["text"])} for u in marked] or NO_ANSWER
    if doc is None or mark_row(doc["text"]) is None:
        return NO_ANSWER
    text = doc["text"]
    if method == "textDocument/references" and \
            word_at(text, params.get("position") or {"line": -1, "character": 0}) != "MARK":
        return NO_ANSWER  # (the places of any other word are the model's: --other, --disk, --norename-nb)
    row = mark_row(text)
    r = mark_range(text)
    if method in ("textDocument/definition", "textDocument/declaration", "textDocument/typeDefinition",
                  "textDocument/implementation"):
        if rows_links(method):
            return [{"originSelectionRange": r, "targetUri": uri, "targetRange": r, "targetSelectionRange": r}]
        return [{"uri": uri, "range": r}]
    if method == "textDocument/references":
        return [{"uri": uri, "range": r}]
    if method == "textDocument/rename":
        if word_at(text, params.get("position") or {"line": -1, "character": 0}) != "MARK":
            return NO_ANSWER
        return {"changes": {uri: [{"range": rng(row, 2, 6), "newText": params.get("newName", "")}]}}
    if method == "textDocument/prepareRename":
        return {"range": rng(row, 2, 6), "placeholder": "MARK"}
    if method == "textDocument/diagnostic":
        return {"kind": "full", "items": rows_diagnostics(text, uri)}
    if method in ("textDocument/formatting", "textDocument/rangeFormatting", "textDocument/rangesFormatting",
                  "textDocument/onTypeFormatting"):
        return [{"range": r, "newText": "# MARKED"}]
    if method == "textDocument/codeAction":
        return [{"title": "fake: rows", "kind": "quickfix", "data": {"uri": uri},
                 "diagnostics": [{"range": r, "message": "mark", "source": NAME}],
                 "edit": {"changes": {uri: [{"range": r, "newText": "# MARKED"}]}}}]
    if method == "codeAction/resolve":
        out = dict(params)
        out["edit"] = {"changes": {uri: [{"range": r, "newText": "# MARKED"}]}}
        return out
    if method == "textDocument/completion":
        return {"isIncomplete": False, "itemDefaults": {"editRange": r}, "items": [
            {"label": "m_range", "data": {"uri": uri}, "textEdit": {"range": r, "newText": "m_range"},
             "additionalTextEdits": [{"range": r, "newText": "# MARKED"}]},
            {"label": "m_insert", "data": {"uri": uri}, "textEdit": {"insert": r, "replace": r, "newText": "m_insert"}},
            {"label": "m_default", "data": {"uri": uri}}]}
    if method == "completionItem/resolve":
        out = dict(params)
        out["detail"] = "resolved"
        out["additionalTextEdits"] = [{"range": r, "newText": "# RESOLVED"}]
        return out
    if method == "textDocument/hover":
        return {"contents": {"kind": "markdown", "value": "mark row %d" % row}, "range": r}
    if method == "textDocument/signatureHelp":
        return {"signatures": [{"label": "mark(x) row %d" % row, "parameters": [{"label": "x"}]}],
                "activeSignature": 0, "activeParameter": 0}
    if method == "textDocument/documentHighlight":
        return [{"range": r, "kind": 1}]
    if method == "textDocument/documentSymbol":
        return [{"name": "mark", "kind": 12, "range": r, "selectionRange": r,
                 "children": [{"name": "child", "kind": 13, "range": r, "selectionRange": r}]}]
    if method == "workspace/symbol":
        return [{"name": "mark", "kind": 12, "location": {"uri": uri, "range": r}, "data": {"uri": uri}}]
    if method == "workspaceSymbol/resolve":
        out = dict(params)
        out["location"] = {"uri": uri, "range": r}
        return out
    if method == "textDocument/foldingRange":
        return [{"startLine": row, "endLine": row, "kind": "region"}]
    if method == "textDocument/selectionRange":
        return [{"range": r, "parent": {"range": r, "parent": {"range": r}}}]
    if method == "textDocument/documentLink":
        return [{"range": r, "target": "file:///fake/target", "data": {"uri": uri}}]
    if method == "documentLink/resolve":
        out = dict(params)
        out["tooltip"] = "resolved"
        out["range"] = r
        return out
    if method == "textDocument/documentColor":
        return [{"range": r, "color": ROWS_RED}]
    if method == "textDocument/colorPresentation":
        return [{"label": "#00ff00", "textEdit": {"range": r, "newText": "#00ff00"},
                 "additionalTextEdits": [{"range": r, "newText": "# MARKED"}]}]
    if method == "textDocument/inlayHint":
        return [{"position": {"line": row, "character": 3}, "data": {"uri": uri},
                 "label": [{"value": "hint", "location": {"uri": uri, "range": r}}],
                 "textEdits": [{"range": r, "newText": "# MARKED"}]}]
    if method == "inlayHint/resolve":
        out = dict(params)
        out["position"] = {"line": row, "character": 3}
        out["tooltip"] = "resolved"
        return out
    if method == "textDocument/codeLens":
        return [{"range": r, "data": {"uri": uri}}]
    if method == "codeLens/resolve":
        out = dict(params)
        out["range"] = r
        out["command"] = {"title": "lens", "command": "fake.lens", "arguments": [{"line": row, "character": 0}]}
        return out
    if method == "textDocument/linkedEditingRange":
        return {"ranges": [r]}
    if method in ("textDocument/prepareCallHierarchy", "textDocument/prepareTypeHierarchy"):
        return [rows_item(uri, r)]
    if method == "callHierarchy/incomingCalls":
        return [{"from": rows_item(uri, r), "fromRanges": [r]}]
    if method == "callHierarchy/outgoingCalls":
        return [{"to": rows_item(uri, r), "fromRanges": [r]}]
    if method in ("typeHierarchy/supertypes", "typeHierarchy/subtypes"):
        return [rows_item(uri, r)]
    if method in ("textDocument/semanticTokens/full", "textDocument/semanticTokens/full/delta",
                  "textDocument/semanticTokens/range"):
        data = rows_tokens(text)
        NEXT_ID[0] += 1
        rid = "tok%d" % NEXT_ID[0]
        if method == "textDocument/semanticTokens/range":
            return {"data": data}
        last = ROWS_TOKENS[0]
        ROWS_TOKENS[0] = (rid, data)
        if method == "textDocument/semanticTokens/full/delta" and last is not None \
                and params.get("previousResultId") == last[0]:
            return {"resultId": rid, "edits": [{"start": 0, "deleteCount": len(last[1]), "data": data}]}
        return {"resultId": rid, "data": data}
    return NO_ANSWER


# ── the places of --twin-doubles ─────────────────────────────────────────────

R_DEF = re.compile(r"^([A-Za-z_.][A-Za-z0-9_.]*)\s*(<-|=)")


def twin_units():
    """[(names, text)] of the places the server holds: a pair (`X.ipynb.R` and `X.ipynb`) has
    both names, `.R` first; any other document one."""
    pairs, plain = [], []
    for uri, doc in DOCS.items():
        if uri.endswith(".ipynb.R") and uri[:-2] in DOCS:
            pairs.append(([uri, uri[:-2]], doc["text"]))
        elif uri.endswith(".ipynb") and uri + ".R" in DOCS:
            continue
        else:
            plain.append(([uri], doc["text"]))
    return pairs + plain


def twin_each(fn):
    """The items of `fn(name, text)` for every name of every place: the `.R` names of the pairs
    first, then their twins, then the single documents."""
    units = twin_units()
    out = []
    for i in (0, 1):
        for names, text in units:
            if len(names) == 2:
                out.extend(fn(names[i], text))
    for names, text in units:
        if len(names) == 1:
            out.extend(fn(names[0], text))
    return out


def twin_def_row(text, word):
    for row, line in enumerate(text.split("\n")):
        m = R_DEF.match(line.strip())
        if m and m.group(1) == word:
            return row
    return None


def twin_wants_link(method):
    key = method.split("/")[-1]
    return bool((((CLIENT_CAPS.get("textDocument") or {}).get(key)) or {}).get("linkSupport"))


def twin_wants_dc():
    return bool(((CLIENT_CAPS.get("workspace") or {}).get("workspaceEdit") or {}).get("documentChanges"))


def twin_wedit(per_name, shape=None):
    """A WorkspaceEdit of [(uri, edits)]: `documentChanges` (a TextDocumentEdit per name) or
    `changes` (a key per name), by `shape` or by what the client announced."""
    dc = (shape == "documentChanges") if shape else twin_wants_dc()
    if dc:
        return {"documentChanges": [
            {"textDocument": {"uri": u, "version": (DOCS.get(u) or {}).get("version")}, "edits": e}
            for u, e in per_name]}
    return {"changes": {u: e for u, e in per_name}}


def twin_names_of(uri):
    for names, _ in twin_units():
        if uri in names:
            return names
    return [uri]


def twin_fixed(uri, row, shape=None):
    """The edit of the actions: the row "# fixed" inserted above `row` in every name of the place of `uri`."""
    return twin_wedit([(n, [{"range": rng(row, 0, 0), "newText": "# fixed\n"}]) for n in twin_names_of(uri)], shape)


def twin_item(name, text, row, word):
    line = text.split("\n")[row]
    col = max(line.find(word), 0)
    sel = rng(row, col, col + u16_len(word))
    return {"name": word, "kind": 12, "uri": name, "range": rng(row, 0, u16_len(line)), "selectionRange": sel,
            "data": {"definition": {"uri": name, "range": sel}}}


def twin_answer(method, params):
    """The answers of --twin-doubles, or NO_ANSWER."""
    td = params.get("textDocument") or {}
    uri = td.get("uri")
    asked = DOCS.get(uri)
    pos = params.get("position") or {"line": -1, "character": 0}
    word = word_at(asked["text"], pos) if asked is not None else None
    units = twin_units()
    if method == "textDocument/references":
        if not word:
            return None
        return twin_each(lambda n, t: [{"uri": n, "range": rng(r, a, b)} for r, a, b in occurrences(t, word)])
    if method in ("textDocument/definition", "textDocument/declaration", "textDocument/typeDefinition",
                  "textDocument/implementation"):
        if not word:
            return []
        ordered = sorted(units, key=lambda u: 0 if uri in u[0] else 1)
        for names, text in ordered:
            row = twin_def_row(text, word)
            if row is None:
                continue
            use = names if (len(names) == 1 or uri.endswith(".ipynb.R")) else [names[1]]
            line = text.split("\n")[row]
            col = line.find(word)
            sel = rng(row, col, col + u16_len(word))
            if twin_wants_link(method):
                _, oa, ob = word_span(asked["text"], pos)
                origin = rng(pos["line"], oa, ob)
                return [{"originSelectionRange": origin, "targetUri": n, "targetRange": rng(row, 0, u16_len(line)),
                         "targetSelectionRange": sel} for n in use]
            return [{"uri": n, "range": sel} for n in use]
        return []
    if method == "textDocument/rename":
        if not word:
            return None
        new = params.get("newName", "")
        per = []
        for i in (0, 1):
            for names, text in units:
                if len(names) == 2:
                    per.append((names[i], text))
        for names, text in units:
            if len(names) == 1:
                per.append((names[0], text))
        return twin_wedit([(n, [{"range": rng(r, a, b), "newText": new} for r, a, b in occurrences(t, word)])
                           for n, t in per if occurrences(t, word)])
    if method == "textDocument/codeAction":
        if asked is None:
            return None
        row = (params.get("range") or {}).get("start", {}).get("line", 0)
        return [
            {"title": "fake twin: edit", "kind": "quickfix", "edit": twin_fixed(uri, row)},
            {"title": "fake twin: resolve", "kind": "quickfix", "data": {"uri": uri, "row": row}},
            {"title": "fake twin: command changes", "kind": "quickfix",
             "command": {"title": "fake twin: command changes", "command": "fake.apply",
                         "arguments": [uri, row, "changes"]}},
            {"title": "fake twin: command documentChanges", "kind": "quickfix",
             "command": {"title": "fake twin: command documentChanges", "command": "fake.apply",
                         "arguments": [uri, row, "documentChanges"]}},
        ]
    if method == "codeAction/resolve":
        data = params.get("data")
        if not isinstance(data, dict) or "uri" not in data:
            return params
        out = dict(params)
        out["edit"] = twin_fixed(data["uri"], data.get("row", 0))
        return out
    if method == "workspace/symbol":
        query = params.get("query", "")
        ws = params.get("fakeForm") == "ws"

        def symbols(n, t):
            out = []
            for row, line in enumerate(t.split("\n")):
                m = R_DEF.match(line)
                if m and query in m.group(1):
                    sym = {"name": m.group(1), "kind": 12,
                           "location": {"uri": n, "range": rng(row, 0, u16_len(line))}}
                    if ws:
                        sym["data"] = {"uri": n, "row": row}
                    out.append(sym)
            return out
        return twin_each(symbols)
    if method == "textDocument/prepareCallHierarchy":
        if not word:
            return None
        ordered = sorted(units, key=lambda u: 0 if uri in u[0] else 1)
        for names, text in ordered:
            row = twin_def_row(text, word)
            if row is not None:
                use = names[0] if (len(names) == 1 or uri.endswith(".ipynb.R")) else names[1]
                return [twin_item(use, text, row, word)]
        return None
    if method == "callHierarchy/incomingCalls":
        item = params.get("item") or {}
        word = item.get("name")

        def calls(n, t):
            out = []
            for row, line in enumerate(t.split("\n")):
                for m in re.finditer(r"(?<![A-Za-z0-9_.])" + re.escape(word) + r"\(", line):
                    d = R_DEF.match(line)
                    out.append({"from": twin_item(n, t, row, d.group(1) if d else word),
                                "fromRanges": [rng(row, u16_len(line[:m.start()]), u16_len(line[:m.start()]) + u16_len(word))]})
            return out
        return twin_each(calls)
    if method == "callHierarchy/outgoingCalls":
        item = params.get("item") or {}
        text = (DOCS.get(item.get("uri")) or {}).get("text")
        if text is None:
            return None
        row = (item.get("range") or {}).get("start", {}).get("line", 0)
        line = text.split("\n")[row]
        out = []
        for m in re.finditer(r"([A-Za-z_.][A-Za-z0-9_.]*)\(", line):
            callee = m.group(1)
            for names, t in units:
                drow = twin_def_row(t, callee)
                if drow is None:
                    continue
                for n in names:
                    out.append({"to": twin_item(n, t, drow, callee),
                                "fromRanges": [rng(row, u16_len(line[:m.start()]), u16_len(line[:m.start()]) + u16_len(callee))]})
                break
        return out
    if method in ("textDocument/completion", "textDocument/hover", "textDocument/signatureHelp",
                  "textDocument/documentHighlight", "textDocument/documentSymbol", "textDocument/documentLink"):
        if asked is None:
            return None
        text = asked["text"]
        if method == "textDocument/completion":
            return {"isIncomplete": False, "items": [
                {"label": m.group(1), "kind": 3, "data": {"uri": uri, "note": "from " + uri}}
                for m in (R_DEF.match(l) for l in text.split("\n")) if m]}
        if method == "textDocument/documentSymbol":
            return [{"name": m.group(1), "kind": 12, "location": {"uri": uri, "range": rng(r, 0, u16_len(l))}}
                    for r, l in enumerate(text.split("\n")) for m in [R_DEF.match(l)] if m]
        if method == "textDocument/documentLink":
            return [{"range": rng(r, l.find("mod.R"), l.find("mod.R") + 5), "target": uri.rsplit("/", 1)[0] + "/mod.R"}
                    for r, l in enumerate(text.split("\n")) if "source(" in l]
        if not word:
            return None
        if method == "textDocument/hover":
            return {"contents": {"kind": "markdown", "value": "```r\n%s\n```" % word}}
        if method == "textDocument/signatureHelp":
            return {"signatures": [{"label": "%s(x)" % word, "parameters": [{"label": [len(word) + 1, len(word) + 2]}]}],
                    "activeSignature": 0, "activeParameter": 0}
        return [{"range": rng(r, a, b), "kind": 2} for r, a, b in occurrences(text, word)]
    return NO_ANSWER


# ── the scoping model of --other, --disk and --norename-nb ───────────────────

SEM = OPTS["other"] or OPTS["disk"] or OPTS["norename_nb"]
SEM_METHODS = ("textDocument/definition", "textDocument/declaration", "textDocument/typeDefinition",
               "textDocument/implementation", "textDocument/references", "textDocument/rename")


def is_nb_uri(uri):
    return uri.startswith("vscode-notebook-cell:") or uri.endswith(".ipynb") or ".ipynb#" in uri


def disk_notebooks():
    """--disk: {notebook file URI: [(`URI#n`, source)]} for every *.ipynb file of the workspace folders, the
    code cells in file order."""
    out = {}
    if not OPTS["disk"]:
        return out
    for root in ROOTS:
        d = unquote(urlparse(root).path) if root.startswith("file:") else root
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for name in names:
            if not name.endswith(".ipynb"):
                continue
            path = os.path.join(d, name)
            try:
                with open(path, encoding="utf-8") as f:
                    nb = json.load(f)
            except (OSError, ValueError):
                continue
            uri = "file://" + quote(path)
            cells = []
            for c in nb.get("cells", []):
                if c.get("cell_type") != "code":
                    continue
                src = c.get("source", "")
                if isinstance(src, list):
                    src = "".join(src)
                cells.append(("%s#%d" % (uri, len(cells)), src))
            out[uri] = cells
    return out


def scopes():
    """The scopes of the model: lists of (document URI, text) in resolution order."""
    out = []
    for uri, doc in DOCS.items():
        if reads(uri, doc):
            out.append([(uri, doc["text"])])
    for nb in NBSTATE.values():
        cells = [(c["document"], CELLS[c["document"]]["text"]) for c in nb.get("cells", [])
                 if c.get("document") in CELLS]
        if cells:
            out.append(cells)
    for cells in disk_notebooks().values():
        out.append(cells)
    return out


def module_of(uri):
    name = unquote(urlparse(uri).path).rsplit("/", 1)[-1]
    return name.rsplit(".", 1)[0]


def binder_in_line(line, word):
    """(kind, column, module) when `line` binds `word`, else None."""
    t = line.lstrip()
    ind = len(line) - len(t)
    for kw in ("async def ", "def ", "class ", "function "):
        if t.startswith(kw):
            name = t[len(kw):]
            if name.startswith(word) and (len(name) == len(word) or name[len(word)] not in IDENT):
                return ("def", ind + len(kw), None)
    m = re.match(r"from\s+([\w.]+)\s+import\s+(.*)$", t) or re.match(r"()import\s+(.*)$", t)
    if m:
        for part in m.group(2).split(","):
            bits = part.strip().strip("()").split(" as ")
            if bits[-1].strip() == word:
                col = line.rfind(word)
                return ("import", col, m.group(1).split(".")[-1] if m.group(1) and len(bits) == 1 else None)
    m = re.match(r"(\w+)\s*=(?!=)", t)
    if m and m.group(1) == word:
        return ("assign", ind, None)
    return None


def resolve(scope, ui, row, col, word):
    """The declaration (URI, row, column) the occurrence of `word` at row/col of document `ui` of `scope`
    resolves to, or None."""
    last = None
    for i in range(ui + 1):
        lines = scope[i][1].split("\n")
        limit = len(lines) if i < ui else row + 1
        for r in range(limit):
            b = binder_in_line(lines[r], word)
            if b is None:
                continue
            if i == ui and r == row and b[1] != col:
                continue
            last = (i, r, b)
    if last is None:
        return None
    i, r, (kind, bcol, module) = last
    if kind == "import" and module:
        for uri, doc in DOCS.items():
            if module_of(uri) != module:
                continue
            for dr, line in enumerate(doc["text"].split("\n")):
                bb = binder_in_line(line, word)
                if bb is not None and bb[0] in ("def", "assign"):
                    return (uri, dr, bb[1])
    return (scope[i][0], r, bcol)


def find_unit(uri):
    for scope in scopes():
        for ui, (u, _) in enumerate(scope):
            if u == uri:
                return scope, ui
    return None


def same_decl(key, word):
    """(uri, row, start, end) of every occurrence of `word` that resolves to `key`, in scope order."""
    out = []
    for scope in scopes():
        for ui, (uri, text) in enumerate(scope):
            for row, a, b in occurrences(text, word):
                if resolve(scope, ui, row, a, word) == key:
                    out.append((uri, row, a, b))
    return out


def sem_symbols(query):
    units = [u for scope in scopes() for u in scope] + list(GONE.items())
    out = []
    for uri, text in units:
        for row, line in enumerate(text.split("\n")):
            t = line.strip()
            if not t.startswith("def "):
                continue
            name = t[4:].split("(")[0].strip()
            if query.lower() in name.lower():
                col = line.find(name)
                out.append({"name": name, "kind": 12,
                            "location": {"uri": uri, "range": rng(row, col, col + len(name))}})
    return out


def other_action_edit(uri):
    return {"changes": {uri: [{"range": rng(0, 0, 0), "newText": "# other\n"}]}}


def sem_answer(method, params):
    """The answer of the model, or NO_ANSWER for a method it does not model."""
    if method == "workspace/symbol":
        return sem_symbols(params.get("query", ""))
    if method == "workspaceSymbol/resolve":
        out = dict(params)
        data = params.get("data") or {}
        loc = dict(params.get("location") or {})
        if "range" in data:
            loc["range"] = data["range"]
        out["location"] = loc
        return out
    uri = (params.get("textDocument") or {}).get("uri")
    if method == "textDocument/codeAction" and OPTS["other"]:
        for nb in NBSTATE.values():
            docs = [c.get("document") for c in nb.get("cells", []) if c.get("document") in CELLS]
            if docs:
                return [
                    {"title": "fake: cell edit", "kind": "quickfix", "edit": other_action_edit(docs[0])},
                    {"title": "fake: cell resolve", "kind": "quickfix", "data": {"uri": docs[0]}},
                ]
        return None
    if method == "codeAction/resolve" and OPTS["other"]:
        data = params.get("data")
        if not isinstance(data, dict) or "uri" not in data:
            return params
        out = dict(params)
        out["edit"] = other_action_edit(data["uri"])
        return out
    if method not in SEM_METHODS:
        return NO_ANSWER
    unit = find_unit(uri)
    if unit is None:
        return None
    scope, ui = unit
    text = scope[ui][1]
    pos = params.get("position") or {"line": -1, "character": 0}
    word, a, b = word_span(text, pos)
    if not word:
        return None
    key = resolve(scope, ui, pos["line"], a, word)
    if key is None:
        return []
    occ = same_decl(key, word)
    if method == "textDocument/rename":
        new = params.get("newName", "")
        changes = {}
        for u, row, x, y in occ:
            if OPTS["norename_nb"] and is_nb_uri(u):
                continue
            changes.setdefault(u, []).append({"range": rng(row, x, y), "newText": new})
        if new.startswith("dc_"):
            return {"documentChanges": [
                {"textDocument": {"uri": u, "version": (DOCS.get(u) or CELLS.get(u) or {}).get("version")},
                 "edits": e} for u, e in changes.items()]}
        return {"changes": changes}
    if method == "textDocument/references" and not (params.get("context") or {}).get("includeDeclaration"):
        occ = [o for o in occ if (o[0], o[1], o[2]) != key]
    if method in ("textDocument/declaration", "textDocument/implementation"):
        return [{"targetUri": u, "targetRange": rng(row, x, y), "targetSelectionRange": rng(row, x, y)}
                for u, row, x, y in occ]
    return [{"uri": u, "range": rng(row, x, y)} for u, row, x, y in occ]


def publish_disk():
    """--workspace-diags: one diagnostic for the first code cell of every notebook file, once."""
    if not (OPTS["disk"] and OPTS["workspace_diags"]):
        return
    for uri, cells in disk_notebooks().items():
        if cells and cells[0][0] not in PUBLISHED_DISK:
            PUBLISHED_DISK.add(cells[0][0])
            send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": {
                "uri": cells[0][0], "diagnostics": [{
                    "range": rng(0, 0, 4), "severity": 1, "code": "fakeDISK", "source": NAME,
                    "message": "diagnostic of the disk reading"}]}})



def first_cell_uri(uri):
    """The URI of the first cell of the notebook that holds cell `uri`."""
    for nb in NBSTATE.values():
        docs = [c.get("document") for c in nb.get("cells", [])]
        if uri in docs:
            return docs[0]
    return uri


def word_span(text, pos):
    """(word, start, end) UTF-16 columns of the identifier at `pos`, or a
    (None, C, C) span at the position."""
    lines = text.split("\n")
    ln, ch = pos["line"], pos["character"]
    if ln < 0 or ln >= len(lines):
        return None, ch, ch
    line = lines[ln]
    i = u16_to_index(line, ch)
    a = i
    while a > 0 and line[a - 1] in IDENT:
        a -= 1
    b = i
    while b < len(line) and line[b] in IDENT:
        b += 1
    if a == b:
        return None, ch, ch
    return line[a:b], u16_len(line[:a]), u16_len(line[:b])


def in_rows(rng_, row):
    return rng_["start"]["line"] <= row <= rng_["end"]["line"]


def notebook_cell_uris(uri):
    """The URIs of the cells of the notebook that holds cell `uri`, in order."""
    for nb in NBSTATE.values():
        docs = [c.get("document") for c in nb.get("cells", [])]
        if uri in docs:
            return [d for d in docs if d in CELLS]
    return [uri]


def def_symbols(text, uri, info):
    """A symbol per `def ` row of `text`: DocumentSymbol with one child, or SymbolInformation."""
    out = []
    for r_, line in enumerate(text.split("\n")):
        t = line.strip()
        if t.startswith("def "):
            name = t[4:].split("(")[0].strip()
            col = line.find(name)
            if info:
                out.append({"name": name, "kind": 12, "location": {"uri": uri, "range": rng(r_, 0, len(line))}})
            else:
                out.append({"name": name, "kind": 12, "range": rng(r_, 0, len(line)),
                            "selectionRange": rng(r_, col, col + len(name)),
                            "children": [{"name": "inner_" + name, "kind": 13, "range": rng(r_, 0, len(line)),
                                          "selectionRange": rng(r_, 0, 3)}]})
    return out


def block_end(lines, r_):
    """(row, column) of the end of the indented block whose header is row r_."""
    last = r_
    for k in range(r_ + 1, len(lines)):
        if lines[k].strip() == "":
            continue
        if lines[k][:1] in (" ", "\t"):
            last = k
        else:
            break
    return last, u16_len(lines[last])


def ident_at(line, col):
    """The identifier that starts at index col of line, or None."""
    b = col
    while b < len(line) and line[b] in IDENT:
        b += 1
    return line[col:b] or None


def ty_symbols(text):
    """The top-level symbols of one cell, the way ty answers them (see the header)."""
    lines = text.split("\n")
    out = []
    for r_, line in enumerate(lines):
        if line[:1] in (" ", "\t", "#", ""):
            continue
        for kw, kind in (("def ", 12), ("class ", 5)):
            if line.startswith(kw):
                name = ident_at(line, len(kw))
                if not name:
                    break
                er, ec = block_end(lines, r_)
                col = u16_len(line[:len(kw)])
                sym = {"name": name, "kind": kind, "range": {"start": {"line": r_, "character": 0},
                                                           "end": {"line": er, "character": ec}},
                       "selectionRange": rng(r_, col, col + u16_len(name))}
                if kind == 5:
                    kids = []
                    for k in range(r_ + 1, er + 1):
                        m = lines[k]
                        if m.startswith("    def "):
                            mname = ident_at(m, 8)
                            if mname:
                                mr, mc = block_end(lines, k)
                                kids.append({"name": mname, "kind": 6,
                                             "range": {"start": {"line": k, "character": 4},
                                                       "end": {"line": mr, "character": mc}},
                                             "selectionRange": rng(k, 8, 8 + u16_len(mname))})
                    sym["children"] = kids
                out.append(sym)
                break
        else:
            name = ident_at(line, 0)
            rest = line[len(name):] if name else ""
            if name and (rest.startswith(" = ") or rest.startswith(": ")) and not rest.startswith(" == "):
                out.append({"name": name, "kind": 13, "range": rng(r_, 0, u16_len(line)),
                            "selectionRange": rng(r_, 0, u16_len(name))})
    return out


def ty_answer(method, params, uri, doc):
    """documentSymbol, definition, documentHighlight and references of a cell as ty answers them (--ty), or
    NO_ANSWER."""
    cells = notebook_cell_uris(uri)
    if method == "textDocument/documentSymbol":
        out = []
        for cu in cells:
            out += ty_symbols(CELLS[cu]["text"])
        return out
    if method == "textDocument/definition":
        pos = params.get("position") or {"line": 0, "character": 0}
        word, a, b = word_span(doc["text"], pos)
        if not word:
            return None
        out = []
        for cu in cells:
            for sym in ty_symbols(CELLS[cu]["text"]):
                if sym["name"] == word:
                    out.append({"targetUri": cu, "targetRange": sym["selectionRange"],
                                "targetSelectionRange": sym["selectionRange"],
                                "originSelectionRange": rng(pos["line"], a, b)})
        return out
    if method in ("textDocument/documentHighlight", "textDocument/references"):
        pos = params.get("position") or {"line": 0, "character": 0}
        word, a, _ = word_span(doc["text"], pos)
        if not word:
            return None
        attr = is_attribute(doc["text"].split("\n")[pos["line"]], a)
        occ = []
        for cu in cells:
            text = CELLS[cu]["text"]
            ls = text.split("\n")
            for r_, x, y in occurrences(text, word):
                if in_code(ls[r_], x) and is_attribute(ls[r_], x) == attr:
                    occ.append((cu, r_, x, y, highlight_kind(ls[r_], x, word)))
        if method == "textDocument/documentHighlight":
            return [{"range": rng(r_, x, y), "kind": k} for _, r_, x, y, k in occ]
        if not (params.get("context") or {}).get("includeDeclaration"):
            first = next((i for i, o in enumerate(occ) if o[4] != 2), None)
            if first is not None:
                occ = occ[:first] + occ[first + 1:]
        return [{"uri": cu, "range": rng(r_, x, y)} for cu, r_, x, y, _ in occ]
    return NO_ANSWER


def highlight_kind(line, col, word):
    """The DocumentHighlightKind ty gives an occurrence of `word` at UTF-16
    column col of line: 3 (write) for an assignment target, 1 (text) for the
    name of a def, a class or an import, 2 (read) for any other."""
    i = u16_to_index(line, col)
    before = line[:i].split()
    after = line[i + len(word):].lstrip()
    if before and before[-1] in ("def", "class", "as", "import"):
        return 1
    if after.startswith("=") and not after.startswith("=="):
        return 3
    return 2


def in_code(line, col):
    """Is UTF-16 column col of line outside a comment and a string?"""
    before = line[:u16_to_index(line, col)]
    return "#" not in before and before.count('"') % 2 == 0 and before.count("'") % 2 == 0


def is_attribute(line, col):
    i = u16_to_index(line, col)
    return i > 0 and line[i - 1] == "."


def two_cell_changes(own, first, own_edits, first_edit):
    changes = {own: list(own_edits)}
    changes.setdefault(first, []).append(first_edit)
    return changes


def cell_answer(method, params, uri, doc):
    """The deterministic answer of a CELL document (see the header), or
    NO_ANSWER for a method it does not model."""
    if OPTS["ty"]:
        r = ty_answer(method, params, uri, doc)
        if r is not NO_ANSWER:
            return r
    text = doc["text"]
    lines = text.split("\n")
    first = first_cell_uri(uri)
    pos = params.get("position") or {"line": 0, "character": 0}
    word, a, b = word_span(text, pos)
    row, col = pos["line"], pos["character"]
    if method == "textDocument/hover":
        if not word:
            return None
        drow = definition_row(text, word)
        return {"contents": {"kind": "markdown",
                             "value": "`%s` defined on row %s of %s (file %s) asked at %d:%d" % (
                                 word, drow, uri, uri, row, col)},
                "range": rng(row, a, b)}
    if method == "textDocument/completion":
        form = params.get("fakeForm", "edit")
        items = []
        for line in lines:
            t = line.strip()
            label = None
            if t.startswith("function "):
                label = t[len("function "):].split("(")[0].strip()
            elif t.startswith("def "):
                label = t[len("def "):].split("(")[0].strip()
            elif " = " in t and t.split(" = ")[0].strip().replace("_", "a").isalnum():
                label = t.split(" = ")[0].strip()
            if not label:
                continue
            item = {"label": label, "data": {"uri": uri, "note": "from " + uri},
                    "additionalTextEdits": [{"range": rng(0, 0, 0), "newText": "# via %s\n" % label}]}
            if form == "edit":
                item["textEdit"] = {"range": rng(row, a, col), "newText": label}
            elif form == "insertreplace":
                item["textEdit"] = {"newText": label, "insert": rng(row, a, col), "replace": rng(row, a, b)}
            else:
                item["textEditText"] = label
            items.append(item)
        out = {"isIncomplete": False, "items": items}
        if form == "defaults":
            out["itemDefaults"] = {"editRange": rng(row, a, b)}
        elif form == "defaults_ir":
            out["itemDefaults"] = {"editRange": {"insert": rng(row, a, col), "replace": rng(row, a, b)}}
        return out
    if method == "completionItem/resolve":
        item = dict(params)
        data = item.get("data") or {}
        te = item.get("textEdit") or {}
        trange = te.get("range") or te.get("insert") or {"start": {"line": 0}}
        item["detail"] = "resolved %s %s got textEdit row %s" % (data.get("uri"), data.get("note"),
                                                                 trange["start"]["line"])
        if data.get("uri") in CELLS:
            item["additionalTextEdits"] = [{"range": rng(0, 0, 0), "newText": "# resolved %s\n" % item.get("label")}]
        return item
    if method == "textDocument/signatureHelp":
        return {"signatures": [{"label": "sig(%s) of %s at %d:%d" % (word or "", uri, row, col),
                                "parameters": [{"label": "a"}]}],
                "activeSignature": 0, "activeParameter": 0}
    if method in ("textDocument/definition", "textDocument/declaration", "textDocument/typeDefinition",
                  "textDocument/implementation", "textDocument/references"):
        if not word:
            return None
        own = {"uri": uri, "range": rng(row, a, b)}
        in_first = {"uri": first, "range": rng(0, 0, 1)}
        other = {"uri": OTHER_FILE, "range": rng(3, 0, 5)}
        if method == "textDocument/definition":
            return [own, in_first, other]
        if method == "textDocument/typeDefinition":
            return own
        if method == "textDocument/references":
            occ = [{"uri": uri, "range": rng(r, x, y)} for r, x, y in occurrences(text, word)]
            return occ + [in_first, other]

        def link(loc, origin=True):
            r = loc["range"]
            out = {"targetUri": loc["uri"], "targetRange": r, "targetSelectionRange": r}
            if origin:
                out["originSelectionRange"] = rng(row, a, b)
            return out
        if method == "textDocument/declaration":
            return [link(own), link(in_first), link(other)]
        return [link(own), link(in_first)]
    if method == "textDocument/documentHighlight":
        if not word:
            return None
        return [{"range": rng(r_, x, y), "kind": highlight_kind(lines[r_], x, word)}
                for r_, x, y in occurrences(text, word)]
    if method == "textDocument/prepareRename":
        if not word:
            return None
        return {"range": rng(row, a, b), "placeholder": word}
    if method == "textDocument/rename":
        if not word:
            return None
        new = params.get("newName", "")
        own_edits = [{"range": rng(r, x, y), "newText": new} for r, x, y in occurrences(text, word)]
        first_edit = {"range": rng(0, 0, 1), "newText": new}
        if new.startswith("dc_"):
            docs = [{"textDocument": {"uri": uri, "version": doc["version"]}, "edits": own_edits}]
            if first != uri:
                fdoc = CELLS.get(first) or {}
                docs.append({"textDocument": {"uri": first, "version": fdoc.get("version")}, "edits": [first_edit]})
            else:
                docs[0]["edits"].append(first_edit)
            docs.append({"kind": "create", "uri": OTHER_FILE})
            return {"documentChanges": docs}
        return {"changes": two_cell_changes(uri, first, own_edits, first_edit)}
    if method == "textDocument/codeAction":
        r = params.get("range") or rng(0, 0, 0)
        diags = (params.get("context") or {}).get("diagnostics") or []
        s, e = r["start"], r["end"]
        edit = {"changes": two_cell_changes(uri, first, [{"range": rng(s["line"], s["character"], s["character"]),
                                                          "newText": "# fix\n"}],
                                            {"range": rng(0, 0, 0), "newText": "# fix\n"})}
        return [
            {"title": "fix R%d:C%d-R%d:C%d diags=%d" % (s["line"], s["character"], e["line"], e["character"],
                                                        len(diags)),
             "kind": "quickfix", "diagnostics": diags, "edit": edit, "data": {"uri": uri}},
            {"title": "later at %s" % uri, "kind": "refactor", "data": {"uri": uri, "n": 2}},
            {"title": "run", "command": {"title": "run", "command": "fake.apply", "arguments": [uri]}},
        ]
    if method == "codeAction/resolve":
        item = dict(params)
        data = item.get("data") or {}
        target = data.get("uri", uri)
        tfirst = first_cell_uri(target)
        diags = item.get("diagnostics") or []
        item["title"] = "%s (resolved diags=%d)" % (item.get("title"), len(diags))
        item["edit"] = {"changes": two_cell_changes(target, tfirst, [{"range": rng(1, 0, 1), "newText": "# fixed"}],
                                                    {"range": rng(0, 0, 1), "newText": "# fixed"})}
        return item
    if method == "textDocument/documentSymbol":
        if params.get("fakeForm") in ("wide", "wideinfo"):
            # the symbols of every cell of the notebook, each range in the rows of its own cell
            # (with "wideinfo" as SymbolInformation, each naming its own cell)
            out = []
            for cu in notebook_cell_uris(uri):
                out += def_symbols(CELLS[cu]["text"], cu, params.get("fakeForm") == "wideinfo")
            return out
        return def_symbols(text, uri, params.get("fakeForm") == "info")
    if method in ("textDocument/semanticTokens/full", "textDocument/semanticTokens/range"):
        r = params.get("range")
        data, pl, pc = [], 0, 0
        for r_, x, y in occurrences(text, "np"):
            if r is not None and not in_rows(r, r_):
                continue
            dl = r_ - pl
            data += [dl, x - pc if dl == 0 else x, 2, 0, 0]
            pl, pc = r_, x
        return {"resultId": "t1", "data": data}
    if method == "textDocument/semanticTokens/full/delta":
        return {"resultId": "t2", "edits": []}
    if method == "textDocument/inlayHint":
        r = params.get("range")
        out = []
        for r_, line in enumerate(lines):
            if "=" not in line or (r is not None and not in_rows(r, r_)):
                continue
            end = u16_len(line)
            out.append({"position": {"line": r_, "character": end},
                        "label": [{"value": ": int", "location": {"uri": uri, "range": rng(r_, 0, 1)}}],
                        "kind": 1, "paddingLeft": True,
                        "textEdits": [{"range": rng(r_, end, end), "newText": ": int"}],
                        "data": {"uri": uri, "row": r_}})
        return out
    if method == "inlayHint/resolve":
        item = dict(params)
        item["tooltip"] = "resolved row %s" % ((item.get("position") or {}).get("line"))
        return item
    return NO_ANSWER


def lint_failure(uri):
    """--lint-file: the failure item of a file: URI whose file is not on disk, else None."""
    if not uri.startswith("file:"):
        return None
    path = unquote(urlparse(uri).path)
    if os.path.exists(path):
        return None
    return {
        "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
        "severity": 1,
        "source": NAME,
        "message": "Failed to run diagnostics: normalizePath(): path[1]=\"%s\": No such file or directory" % path,
    }


def publish(uri):
    doc = DOCS.get(uri)
    if doc is not None and not reads(uri, doc) and not OPTS["lint_file"]:
        return
    failed = lint_failure(uri) if OPTS["lint_file"] and doc else None
    if failed:
        items = [failed]
    else:
        items = err_items(doc["text"], uri if EXTS is not None else None) if doc else []
        if OPTS["rows"] and doc:
            items = items + rows_diagnostics(doc["text"], uri)
    msg = {"uri": uri, "diagnostics": items}
    if doc:
        msg["version"] = doc["version"]
    send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": msg})


def publish_cell(uri, empty=False):
    doc = CELLS.get(uri)
    msg = {"uri": uri, "diagnostics": [] if (empty or doc is None) else err_items(doc["text"], uri)}
    if doc is not None:
        msg["version"] = doc["version"]
    send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": msg})


def pushes_cells():
    return OPTS["push"] or "diagnosticProvider" not in CAPS


def push_cells_now():
    # from now on as --push, starting with every open cell document
    OPTS["push"] = True
    for uri in list(CELLS):
        publish_cell(uri)


def open_cell_doc(item):
    CELLS[item["uri"]] = {
        "version": item.get("version"),
        "text": item.get("text", ""),
        "languageId": item.get("languageId"),
    }


def on_notebook_change(params):
    nb = params["notebookDocument"]
    state = NBSTATE.get(nb["uri"])
    if state is None:
        log("note", {"error": "notebookDocument/didChange for a notebook that is not open", "uri": nb["uri"]})
        return
    state["version"] = nb.get("version")
    cells = (params.get("change") or {}).get("cells") or {}
    touched, closed = [], []
    structure = cells.get("structure")
    if structure:
        arr = structure.get("array") or {}
        start = arr.get("start", 0)
        count = arr.get("deleteCount", 0)
        if start < 0 or start + count > len(state["cells"]):
            log("note", {"error": "array change outside the cell list: %s" % json.dumps(arr), "uri": nb["uri"]})
        else:
            state["cells"][start:start + count] = arr.get("cells") or []
        for item in structure.get("didOpen") or []:
            open_cell_doc(item)
            touched.append(item["uri"])
        for ident in structure.get("didClose") or []:
            gone = CELLS.pop(ident["uri"], None)
            if gone is not None:
                GONE[ident["uri"]] = gone["text"]
            closed.append(ident["uri"])
    for tc in cells.get("textContent") or []:
        d = tc["document"]
        doc = CELLS.get(d["uri"])
        if doc is None:
            log("note", {"error": "text change for a cell document that is not open", "uri": d["uri"]})
            continue
        for ch in tc.get("changes", []):
            doc["text"], err = apply_change(doc["text"], ch)
            if err:
                log("note", {"error": err, "uri": d["uri"]})
        doc["version"] = d.get("version")
        touched.append(d["uri"])
    if pushes_cells():
        for uri in touched:
            publish_cell(uri)
        for uri in closed:
            publish_cell(uri, empty=True)


# --publish-debounce: the timer of each document, restarted by each change
QUIET_TIMERS = {}


def publish_when_quiet(uri):
    if OPTS["publish_debounce"] is None:
        publish(uri)
        return
    old = QUIET_TIMERS.pop(uri, None)
    if old is not None:
        old.cancel()

    def fire():
        with IO_LOCK:
            if QUIET_TIMERS.get(uri) is t:
                del QUIET_TIMERS[uri]
                publish(uri)
    t = threading.Timer(float(OPTS["publish_debounce"]) / 1000.0, fire)
    t.daemon = True
    QUIET_TIMERS[uri] = t
    t.start()


def on_notification(method, params):
    with IO_LOCK:
        on_notification_locked(method, params)


def on_notification_locked(method, params):
    if method == "textDocument/didOpen":
        td = params["textDocument"]
        DOCS[td["uri"]] = {
            "version": td.get("version"),
            "text": td.get("text", ""),
            "languageId": td.get("languageId"),
            "saved": None,
        }
        publish_when_quiet(td["uri"])
        publish_disk()
    elif method == "textDocument/didChange":
        td = params["textDocument"]
        doc = DOCS.get(td["uri"])
        if doc is None:
            log("note", {"error": "didChange for a document that is not open", "uri": td["uri"]})
            return
        for ch in params.get("contentChanges", []):
            doc["text"], err = apply_change(doc["text"], ch)
            if err:
                log("note", {"error": err, "uri": td["uri"]})
        doc["version"] = td.get("version")
        publish_when_quiet(td["uri"])
    elif method == "textDocument/didSave":
        doc = DOCS.get(params["textDocument"]["uri"])
        if doc is not None:
            doc["saved"] = params.get("text")
    elif method == "textDocument/didClose":
        uri = params["textDocument"]["uri"]
        DOCS.pop(uri, None)
        send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
              "params": {"uri": uri, "diagnostics": []}})
    elif method == "notebookDocument/didOpen":
        nb = params["notebookDocument"]
        NOTEBOOKS[nb["uri"]] = params
        NBSTATE[nb["uri"]] = {"version": nb.get("version"), "cells": list(nb.get("cells") or []), "saves": 0}
        for item in params.get("cellTextDocuments") or []:
            open_cell_doc(item)
        if pushes_cells():
            for item in params.get("cellTextDocuments") or []:
                publish_cell(item["uri"])
    elif method == "notebookDocument/didChange":
        on_notebook_change(params)
    elif method == "notebookDocument/didSave":
        state = NBSTATE.get(params["notebookDocument"]["uri"])
        if state is not None:
            state["saves"] += 1
    elif method == "notebookDocument/didClose":
        uri = params["notebookDocument"]["uri"]
        NOTEBOOKS.pop(uri, None)
        NBSTATE.pop(uri, None)
        for ident in params.get("cellTextDocuments") or []:
            gone = CELLS.pop(ident["uri"], None)
            if gone is not None:
                GONE[ident["uri"]] = gone["text"]
            if pushes_cells():
                publish_cell(ident["uri"], empty=True)
    elif method == "exit":
        end_late()
        sys.exit(0)


def on_request(method, params):
    if method == "initialize":
        CLIENT_CAPS.update(params.get("capabilities") or {})
        if OPTS["init_delay"]:
            time.sleep(float(OPTS["init_delay"]) / 1000.0)
        for f in params.get("workspaceFolders") or []:
            ROOTS.append(f.get("uri"))
        if params.get("rootUri") and params["rootUri"] not in ROOTS:
            ROOTS.append(params["rootUri"])
        caps = dict(CAPS)
        if OPTS["willsave"] or OPTS["save"]:
            sync = caps.get("textDocumentSync")
            sync = dict(sync) if isinstance(sync, dict) else {"openClose": True, "change": sync or 1}
            sync["willSaveWaitUntil"] = True
            if OPTS["save"]:
                sync["willSave"] = True
                sync["save"] = {"includeText": True}
            caps["textDocumentSync"] = sync
        return {"capabilities": caps, "serverInfo": {"name": NAME, "version": "0"}}
    if method == "shutdown":
        return None
    if method == "fake/state":
        if params.get("hex"):
            return {"name": NAME, "documents": {k.encode("utf-8").hex(): v for k, v in DOCS.items()},
                    "notebooks": NOTEBOOKS, "cells": CELLS, "nb": NBSTATE}
        return {"name": NAME, "documents": DOCS, "notebooks": NOTEBOOKS, "cells": CELLS, "nb": NBSTATE}
    if method == "fake/applyedit":
        # (a `row` puts the edit at that row; a `version` makes it a versioned TextDocumentEdit)
        NEXT_ID[0] += 1
        edit = {"range": rng(params.get("row", 0), 0, 0), "newText": params.get("text", "")}
        if params.get("version") is not None:
            wedit = {"documentChanges": [{"textDocument": {"uri": params["uri"], "version": params["version"]},
                                          "edits": [edit]}]}
        else:
            wedit = {"changes": {params["uri"]: [edit]}}
        send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
              "params": {"label": "fake", "edit": wedit}})
        return None
    if method == "workspace/executeCommand":
        args = params.get("arguments") or []
        cell = args[0] if args else None
        NEXT_ID[0] += 1
        if OPTS["twin_doubles"] and params.get("command") == "fake.apply" and cell:
            shape = args[2] if len(args) > 2 else None
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": "fake.apply " + str(shape), "edit": twin_fixed(cell, args[1] if len(args) > 1 else 0, shape)}})
        elif OPTS["twin_doubles"] and params.get("command") == "fake.show" and cell:
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "window/showDocument",
                  "params": {"uri": cell, "selection": rng(1, 0, 2), "takeFocus": True}})
        elif OPTS["edits"] and OPTS["whole_doc"] and cell in DOCS and params.get("command") in ("fake.apply", "fake.applydc"):
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": params.get("command"),
                             "edit": whole_doc_workspace_edit(cell, params.get("command") == "fake.applydc")}})
        elif OPTS["edits"] and OPTS["fixall"] and params.get("command") in ("fake.fixall", "fake.fixalldc") and cell:
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": params.get("command"),
                             "edit": fixall_workspace_edit(cell, params.get("command") == "fake.fixalldc")}})
        elif OPTS["edits"] and params.get("command") == "fake.apply" and cell:
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": "fake.apply", "edit": fixed_edit(cell, args[1] if len(args) > 1 else 0)}})
        elif OPTS["edits"] and params.get("command") == "fake.applydc" and cell:
            row = args[1] if len(args) > 1 else 0
            doc = DOCS.get(cell) or CELLS.get(cell) or {}
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": "fake.applydc", "edit": {"documentChanges": [
                      {"textDocument": {"uri": cell, "version": doc.get("version")},
                       "edits": [{"range": rng(row, 0, 0), "newText": "# fixed\n"}]}]}}})
        elif params.get("command") == "fake.apply" and cell:
            first = first_cell_uri(cell)
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": "fake.apply", "edit": {"changes": two_cell_changes(
                      cell, first, [{"range": rng(0, 0, 0), "newText": "# applied\n"}],
                      {"range": rng(0, 0, 0), "newText": "# applied\n"})}}})
        elif params.get("command") == "fake.applydc" and cell:
            first = first_cell_uri(cell)
            docs = [{"textDocument": {"uri": cell, "version": (CELLS.get(cell) or {}).get("version")},
                     "edits": [{"range": rng(0, 0, 0), "newText": "# applied dc\n"}]}]
            if first != cell:
                docs.append({"textDocument": {"uri": first, "version": (CELLS.get(first) or {}).get("version")},
                             "edits": [{"range": rng(0, 0, 0), "newText": "# applied dc\n"}]})
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/applyEdit",
                  "params": {"label": "fake.applydc", "edit": {"documentChanges": docs}}})
        elif params.get("command") == "fake.show" and cell:
            sel = rng(1, 0, 2)
            if OPTS["rows"] and cell in DOCS and mark_row(DOCS[cell]["text"]) is not None:
                sel = mark_range(DOCS[cell]["text"])
            send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "window/showDocument",
                  "params": {"uri": cell, "selection": sel, "takeFocus": True}})
        return None
    if method == "fake/refresh":
        NEXT_ID[0] += 1
        send({"jsonrpc": "2.0", "id": "srv%d" % NEXT_ID[0], "method": "workspace/diagnostic/refresh"})
        return None
    if method == "fake/pushcells":
        push_cells_now()
        return None
    if method == "fake/delay":
        DELAY_NEXT[0] = (params.get("ms", 0), params.get("method"))
        return None
    if method == "fake/pushonpull":
        PUSH_ON_PULL[0] = params.get("delay_ms", 0)
        return None
    if method == "fake/publish":
        msg = {"uri": params["uri"], "diagnostics": params.get("diagnostics", [])}
        if params.get("version") is not None:
            msg["version"] = params["version"]
        send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": msg})
        return None
    if method == "fake/publishdup" and OPTS["twin_doubles"]:
        # for the twin of the `.R` name `uri`: the same diagnostic twice, the related location of one
        # naming the `.R` name and of the other the twin
        twin = params["uri"][:-2] if params["uri"].endswith(".R") else params["uri"]
        diags = []
        for name in (params["uri"], twin):
            r = rng(0, 0, 1)
            diags.append({"range": r, "severity": 2, "source": NAME, "message": "dup",
                          "relatedInformation": [{"location": {"uri": name, "range": r}, "message": "here"}]})
        send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
              "params": {"uri": twin, "diagnostics": diags}})
        return None
    if method == "fake/setpull":
        uri = params.get("uri")
        if uri is None:
            PULL_ITEMS[0] = params.get("items")
        elif params.get("fail"):
            PULL_FAIL.add(uri)
        elif params.get("items") is None:
            PULL_BY_URI.pop(uri, None)
            PULL_FAIL.discard(uri)
        else:
            PULL_BY_URI[uri] = params["items"]
            PULL_FAIL.discard(uri)
        return None
    if method == "textDocument/diagnostic" and "diagnosticProvider" in CAPS:
        uri = params["textDocument"]["uri"]
        if uri in PULL_FAIL:
            raise RpcError(-32603, "pull failed for " + uri)
        cell = CELLS.get(uri)
        if cell is not None and PUSH_ON_PULL[0] is not None:
            delay, PUSH_ON_PULL[0] = PUSH_ON_PULL[0], None
            push_cells_now()
            time.sleep(delay / 1000.0)
        if cell is not None:
            items = PULL_BY_URI.get(uri)
            if items is None:
                items = err_items(cell["text"], uri)
            key = json.dumps(items, sort_keys=True)
            last = RESULT_IDS.get(uri)
            if last is None or last[0] != key:
                NEXT_ID[0] += 1
                last = (key, "r%d" % NEXT_ID[0])
                RESULT_IDS[uri] = last
            if params.get("previousResultId") == last[1]:
                return {"kind": "unchanged", "resultId": last[1]}
            return {"kind": "full", "resultId": last[1], "items": items}
        if uri in PULL_BY_URI:
            items = PULL_BY_URI[uri]
        elif PULL_ITEMS[0] is not None:
            items = PULL_ITEMS[0]
        else:
            doc = DOCS.get(uri)
            if OPTS["rows"] and doc and mark_row(doc["text"]) is not None:
                items = rows_diagnostics(doc["text"], uri)
            else:
                items = err_items(doc["text"]) if doc else []
        if not OPTS["pull_ids"]:
            return {"kind": "full", "items": items}
        key = json.dumps(items, sort_keys=True)
        last = RESULT_IDS.get(uri)
        if last is None or last[0] != key:
            NEXT_ID[0] += 1
            last = (key, "r%d" % NEXT_ID[0])
            RESULT_IDS[uri] = last
        if params.get("previousResultId") == last[1]:
            return {"kind": "unchanged", "resultId": last[1]}
        return {"kind": "full", "resultId": last[1], "items": items}
    if DELAY_NEXT[0] is not None and method.startswith("textDocument/") and DELAY_NEXT[0][1] in (None, method):
        (delay, _), DELAY_NEXT[0] = DELAY_NEXT[0], None
        time.sleep(delay / 1000.0)
    if OPTS["rows"]:
        ans = rows_answer(method, params)
        if ans is not NO_ANSWER:
            return ans
    if OPTS["twin_doubles"]:
        ans = twin_answer(method, params)
        if ans is not NO_ANSWER:
            return ans
    if SEM:
        ans = sem_answer(method, params)
        if ans is not NO_ANSWER:
            return ans
    if OPTS["save"] and method == "textDocument/willSaveWaitUntil":
        uri = (params.get("textDocument") or {}).get("uri")
        if uri not in DOCS:
            return None
        text = DOCS[uri]["text"]
        return [{"range": whole_range(text), "newText": "# saved\n" + text}]
    if OPTS["edits"] or OPTS["autoimport"] or (OPTS["willsave"] and method == "textDocument/willSaveWaitUntil"):
        ans = edits_answer(method, params)
        if ans is not NO_ANSWER:
            return ans
    return language_answer(method, params)


# --strict-resolve: the code actions the server answered, by title (as JSON text of their edit and diagnostics)
SENT_ACTIONS = {}


def action_key(action):
    return json.dumps({"edit": action.get("edit"), "diagnostics": action.get("diagnostics")}, sort_keys=True)


# --strict-resolve: the completion items the server answered, by label (as JSON text of their rows)
SENT_ITEMS = {}


def item_key(item):
    return json.dumps({"textEdit": item.get("textEdit"), "additionalTextEdits": item.get("additionalTextEdits")},
                      sort_keys=True)


def strict_request(method, params):
    """on_request, with the code actions kept and their resolves checked (--strict-resolve)."""
    if OPTS["strict_resolve"] and method == "codeAction/resolve" and isinstance(params, dict):
        kept = SENT_ACTIONS.get(params.get("title"))
        if kept is not None:
            edit = params.get("edit")
            if isinstance(edit, dict) and isinstance(edit.get("changes"), list):
                why = "invalid type: sequence, expected a map"
            elif action_key(params) != kept[0]:
                why = "the action is not the one the server made: got %s, made %s" % (action_key(params), kept[0])
            else:
                return json.loads(kept[1])
            send({"jsonrpc": "2.0", "method": "window/showMessage",
                  "params": {"type": 1, "message": "%s failed to handle a request from the editor." % NAME}})
            raise RpcError(-32602, why)
    if OPTS["strict_resolve"] and method == "completionItem/resolve" and isinstance(params, dict):
        kept = SENT_ITEMS.get(params.get("label"))
        if kept is not None and item_key(params) != kept:
            send({"jsonrpc": "2.0", "method": "window/showMessage",
                  "params": {"type": 1, "message": "%s failed to handle a request from the editor." % NAME}})
            raise RpcError(-32602, "the item is not the one the server made: got %s, made %s" % (item_key(params), kept))
    result = on_request(method, params)
    if OPTS["strict_resolve"] and method == "textDocument/completion" and isinstance(result, (dict, list)):
        for it in (result.get("items") if isinstance(result, dict) else result) or []:
            if isinstance(it, dict) and isinstance(it.get("label"), str):
                SENT_ITEMS[it["label"]] = item_key(it)
    if OPTS["strict_resolve"] and method == "textDocument/codeAction" and isinstance(result, list):
        for a in result:
            # (a CodeAction; a Command, whose `command` is its name, is never resolved)
            if isinstance(a, dict) and isinstance(a.get("title"), str) and not isinstance(a.get("command"), str):
                SENT_ACTIONS[a["title"]] = (action_key(a), json.dumps(a))
    return result


# --answer-delay: the answers wait here for their time, in order
DELAY_MS = float(OPTS["answer_delay"]) if OPTS["answer_delay"] else 0
LATE = queue.Queue()


def late_sender():
    while True:
        due, reply = LATE.get()
        wait = due - time.time()
        if wait > 0:
            time.sleep(wait)
        send(reply)


def end_late():
    """With --exit-delay, the time the server takes to end."""
    if OPTS["exit_delay"]:
        time.sleep(float(OPTS["exit_delay"]) / 1000.0)


def main():
    if DELAY_MS:
        threading.Thread(target=late_sender, daemon=True).start()
    while True:
        msg = read_message()
        if msg is None:
            end_late()
            return
        log("in", msg)
        method = msg.get("method")
        if method is None:
            continue
        if "id" in msg:
            try:
                reply = {"jsonrpc": "2.0", "id": msg["id"], "result": strict_request(method, msg.get("params") or {})}
            except RpcError as e:
                reply = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": e.code, "message": e.message}}
            if DELAY_MS and method not in ("initialize", "shutdown") and not method.startswith("fake/"):
                LATE.put((time.time() + DELAY_MS / 1000.0, reply))
            else:
                send(reply)
        else:
            on_notification(method, msg.get("params") or {})


if __name__ == "__main__":
    main()
