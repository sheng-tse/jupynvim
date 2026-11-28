-- The child of tests/spec/jit/jitguard_spec.lua J4: starves this process of
-- machine code, then runs the spec named by JNV_STARVE_SPEC in it (as
-- `luafile` would). It prints
--
--   JNV_J4 mode=starved|immune|failed <detail>
--
-- first (the modes are those of storm_child.lua), and exits 4 when the
-- starvation did not take for no known reason. A spec that fails exits by
-- itself; one that passes returns, and the caller's -c "qa!" ends the run.
-- Run from the repo root:
--   JNV_STARVE_SPEC=tests/spec/cells/cellops_spec.lua nvim --headless -u NONE \
--     -c "luafile tests/lib/jit/starved_run.lua" -c "qa!"
local S = loadfile("tests/lib/jit/mcode_starve.lua")("module")
local ok, r = pcall(S.starve)
if ok then
  io.write(("JNV_J4 mode=starved %d mappings, %d aborts after\n"):format(r.fills, r.aborts_after))
elseif type(r) == "table" and r.immune then
  io.write("JNV_J4 mode=immune " .. tostring(r) .. "\n")
else
  io.write("JNV_J4 mode=failed " .. tostring(r) .. "\n")
  vim.cmd("cquit 4")
end
dofile(assert(vim.env.JNV_STARVE_SPEC, "JNV_STARVE_SPEC names the spec to run"))
