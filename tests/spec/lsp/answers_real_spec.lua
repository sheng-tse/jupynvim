-- The real-server cases of answers_spec.lua, as a spec of their own: real ty, basedpyright, pyright, pylsp, julials
-- and the R languageserver (r_language_server with the package version 0.3.20, and r_language_server_0318 with 0.3.18,
-- which names each place of a notebook shown under two names under both), each asked from mod.py, mod.jl or mod.R
-- and from the notebook: references, definition, rename, diagnostics, and for the R server also workspace/symbol,
-- call hierarchy and the answers that name no place twice, and basedpyright asked for a rename while a timer draws
-- one more output row every 33 ms (the server holds the code as of its last change and every row between it and
-- the notebook goes through the layout it holds: every occurrence renamed, no other row changed, the diagnostics
-- of c3 on c3's rows). They need JUPYNVIM_TEST_LSP_ENV, the folder
-- tests/lib/lsp/provision.sh made (it installs 0.3.18 into DIR/r/lib-0.3.18); with it unset, or a server missing
-- there, that server prints SKIP and nothing else fails. answers_spec.lua alone runs the fake servers (everything,
-- with JNV_ANSWERS_PART=all).
--
-- The real servers take minutes, so tests/run_all.sh runs this spec once for each group of servers (the comma list
-- JNV_ANSWERS_SERVERS, the helper answers_real there), each section well under the 300 s a spec may run; with
-- JNV_ANSWERS_SERVERS unset every server found runs.
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/answers_real_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.
vim.env.JNV_ANSWERS_PART = "real"
dofile(vim.fn.getcwd() .. "/tests/spec/lsp/answers_spec.lua")
