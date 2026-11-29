#!/bin/sh
# Runs inside the container of tests/container/outputs/image_linux.sh (a Debian or an Ubuntu with no fontconfig of its own):
# the questions the image library asks fontconfig (`fc-match`), in four states of the machine, inside the real
# Neovim for Linux with the real library. The programs are stand-ins that record what they were asked and with which
# LD_LIBRARY_PATH, so what the library does is read from their records:
#   a  the machine has /usr/bin/fc-match and LD_LIBRARY_PATH is set: it is asked 7 times, never with the variable
#   b  the machine has it and another fc-match is first on PATH: the one on PATH is not asked at all
#   c  the machine has none, one is first on PATH: it is asked 7 times, and keeps the variable
#   d  there is none anywhere: nothing is asked and the drawing still comes (the fixed lists decide)
# Mounted: /r the tree (lua/), /so the library, /n Neovim, /l tests/lib/outputs; TMPDIR is set by the caller. Prints one line
# for each fact.
set -u
W="$(mktemp -d "$TMPDIR/jnv_fc.XXXXXX")"
mkdir -p "$W/env"
fake() { # fake CALLS PATH
  printf '#!/bin/sh\necho "$LD_LIBRARY_PATH|$3" >> %s\nprintf "Liberation Serif"\n' "$1" > "$2"
  chmod +x "$2"
}
run() { # run NAME PATH LD_LIBRARY_PATH
  PATH="$2" LD_LIBRARY_PATH="$3" IM_ROOT=/r JUPYNVIM_NATIVE=/so/libjupynvim.so /n/bin/nvim --headless -u NONE \
    -c "luafile /l/image_fc_ask.lua" -c "cquit 3" > "$W/run_$1.out" 2>&1
  grep -aE '^(status|took|error|children)' "$W/run_$1.out" | cut -c1-220 | sed "s/^/$1: /"
}
lines() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
keep() { if [ -f "$1" ]; then grep -c 'nonexistent' "$1"; else echo 0; fi; }

: > $W/m_calls; : > $W/p_calls
fake $W/m_calls /usr/bin/fc-match
fake $W/p_calls $W/env/fc-match

run a /usr/bin:/bin /nonexistent/lib
echo "FACT a calls=$(lines $W/m_calls) keeping=$(keep $W/m_calls)"

: > $W/m_calls; : > $W/p_calls
run b $W/env:/usr/bin:/bin ""
echo "FACT b machine=$(lines $W/m_calls) path=$(lines $W/p_calls)"

: > $W/m_calls; : > $W/p_calls
rm /usr/bin/fc-match
run c $W/env:/usr/bin:/bin /nonexistent/lib
echo "FACT c calls=$(lines $W/p_calls) keeping=$(keep $W/p_calls)"

: > $W/p_calls
rm $W/env/fc-match
run d $W/env:/usr/bin:/bin ""
echo "FACT d calls=$(lines $W/p_calls)"
