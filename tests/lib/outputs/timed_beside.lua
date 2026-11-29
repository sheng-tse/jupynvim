-- The timed checks of the image specs (and stream_writer_spec's H11f, which waits for ps, and W1's scan time) beside other
-- sections of a parallel suite.
--
-- In a suite that runs several sections at once a section's first run has others running beside it, so a
-- check whose verdict is a duration (a median of milliseconds against a limit) can fail on noise that is not
-- the code's. tests/lib/suite/sections.sh gives each first run JNV_SECTION_QUIET, the name of a file: a run
-- that cannot decide writes one line there and ends 0, and the suite runs it again alone, where the same limit
-- decides. This module is the one place the image specs do that:
--
--   local T = require("timed_beside")              -- tests/lib/outputs is on package.path
--   T.check(chk, name, ok, detail)                 -- ok: the timed verdict alone (the limit is the caller's)
--   T.finish(fails, "ALL ... CHECKS PASSED", "LABEL")   -- the last call of the spec
--
-- check: a timed check within its limit passes through chk. One over it (ok false) is judged only when there is
-- no JNV_SECTION_QUIET (a run by hand, JNV_JOBS=1, --section NAME, the suite's second run alone): chk(name,
-- false, detail). With JNV_SECTION_QUIET set it is deferred: its name is kept, "  deferred NAME  -- DETAIL" is
-- printed and no failure is counted. A check that mixes a structural condition with its timing passes `also`,
-- the structural part: false is a failure in every run, deferral never hides it (the better way is two checks,
-- one structural and one timed).
-- finish: with no failure and something deferred, one line "N timing check(s) over their limit beside other
-- sections: A; B" goes to the file and the spec ends 0 with a DEFERRED line, so the suite runs it again alone.
-- With no failure and nothing deferred it prints its pass line and ends 0; a failure ends 1, and a first run
-- that fails is never run again.
--
-- JNV_IMAGE_FORCE_OVER=1 makes every timed check read as over its limit. It is for the tests of this rule
-- only (tests/spec/suite/image_beside_spec.sh), never set by the suite.

local M = {}
local deferred = {}

-- quiet: a file named by the runner, so this is a first run beside other sections
function M.quiet() return (vim.env.JNV_SECTION_QUIET or "") ~= "" end

-- over: every timed check reads as over its limit (the tests of this rule)
function M.over() return vim.env.JNV_IMAGE_FORCE_OVER == "1" end

-- the names deferred so far
function M.deferred() return deferred end

-- note a check another editor deferred (a case run in an editor of its own, whose "  deferred NAME  -- DETAIL" line
-- this run reads): this run's finish names it in the file
function M.note(name) deferred[#deferred + 1] = name end

function M.check(chk, name, ok, detail, also)
  if also == false then
    chk(name, false, detail)
    return
  end
  if ok and not M.over() then
    chk(name, true)
    return
  end
  if M.over() then detail = tostring(detail or "") .. " (JNV_IMAGE_FORCE_OVER=1)" end
  if M.quiet() then
    io.write("  deferred " .. name .. "  -- " .. tostring(detail) .. "\n")
    deferred[#deferred + 1] = name
    return
  end
  chk(name, false, detail)
end

function M.finish(fails, pass_line, fail_label)
  if fails == 0 and #deferred > 0 then
    local f = assert(io.open(vim.env.JNV_SECTION_QUIET, "w"))
    f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred, table.concat(deferred, "; ")))
    f:close()
    io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
    vim.cmd("qa!")
  elseif fails == 0 then
    io.write("\n" .. pass_line .. "\n")
    vim.cmd("qa!")
  else
    io.write(("\n%s: %d CHECK(S) FAILED\n"):format(fail_label, fails))
    vim.cmd("cquit 1")
  end
end

return M
