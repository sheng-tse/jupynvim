-- The limits of the work budgets (D20): what tests/lib/cells/perfclock.lua's PC.work compares a reading with.
-- A limit bounds work, not time: a time changes with the host (the clock of its cores, its caches, the collector's
-- steps for garbage other code made), and the work of the same code does not.
--
-- { [id] = { [stat] = limit } }: id is the check's name (a typed key: "key <page>"), stat "p50", "p95" or "mean" of the
-- readings; a limit is thousands of the thread's instructions, or KB of Lua garbage for an id ending " kb".
-- The rule: 1.25 times the largest reading of three runs on each supported Neovim version (0.12.6 and 0.11.5) on arm64
-- macOS, rounded up to two significant digits (ids ending " kb": rounded up to one decimal).
-- To read a limit again: JNV_PC_CAL=1 with the spec (tests/spec/cells/cellbox_spec.lua) or with
-- tests/screen/cells/cellbox_screen.sh (the cases that judge the id); every judged reading then prints a line
-- "cal<TAB>id<TAB>stat<TAB>value" and passes.
-- A limit rises only with the reason for the added work, written beside it.
return {
  ["key ascii at 200x55"] = { mean = 670 },
  ["key ascii at 200x55 kb"] = { mean = 17.2 },
  ["key ascii at 80x60"] = { mean = 490 },
  ["key ascii at 80x60 kb"] = { mean = 17.1 },
  ["key ascii at 80x60 with eol marks on every 2nd line"] = { mean = 650 },
  ["key ascii at 80x60 with eol marks on every 2nd line kb"] = { mean = 19.1 },
  ["key ascii at 80x60 with inline marks on every 2nd line"] = { mean = 630 },
  ["key ascii at 80x60 with inline marks on every 2nd line kb"] = { mean = 21.3 },
  ["key cjk at 200x55"] = { mean = 1100 },
  ["key cjk at 200x55 kb"] = { mean = 18.8 },
  ["key cjk at 200x55 with inline marks on every 2nd line"] = { mean = 1300 },
  ["key cjk at 200x55 with inline marks on every 2nd line kb"] = { mean = 27.5 },
  ["key code at 120x60 with eol marks on every 2nd line"] = { mean = 260 },
  ["key code at 120x60 with eol marks on every 2nd line kb"] = { mean = 7.7 },
  ["key code at 120x60 with inline marks on every 2nd line"] = { mean = 240 },
  ["key code at 120x60 with inline marks on every 2nd line kb"] = { mean = 6.7 },
  ["key code at 200x55 with inline marks on every 2nd line"] = { mean = 250 },
  ["key code at 200x55 with inline marks on every 2nd line kb"] = { mean = 6.7 },
  ["key code at 80x40 with inline marks on every 2nd line"] = { mean = 330 },
  ["key code at 80x40 with inline marks on every 2nd line kb"] = { mean = 9.8 },
  ["key lua notebook at 60 columns"] = { mean = 500 },
  ["key lua notebook at 60 columns kb"] = { mean = 17.2 },
  ["key lua notebook at 80 columns"] = { mean = 520 },
  ["key lua notebook at 80 columns kb"] = { mean = 17.3 },
}
