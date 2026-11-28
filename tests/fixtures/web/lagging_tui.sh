#!/bin/sh
# lagging_tui.sh <work>: a stand-in for nvim in tests/screen/web/web_screen.sh's S0,
# the check of the screen barrier itself. It takes each command line at
# once and draws late: for each line read it takes N from "__sync(N)",
# writes N to <work>/sync at once (as nvim's __sync does, through a tmp
# file and a rename), and a second later prints "late line N" and then
# ":lua __sync(N)" as its last line, as nvim's command line shows the
# command it ran. A line holding :qa ends it.
work=${1:?usage: lagging_tui.sh <work>}
stty -echo 2> /dev/null
echo "first line"
while IFS= read -r line; do
  case "$line" in
    *:qa*) exit 0 ;;
  esac
  n=$(printf '%s\n' "$line" | sed -n 's/.*__sync(\([0-9][0-9]*\)).*/\1/p')
  [ -n "$n" ] || continue
  printf '%s' "$n" > "$work/sync.tmp" && mv -f "$work/sync.tmp" "$work/sync"
  sleep 1
  echo "late line $n"
  printf ':lua __sync(%s)\n' "$n"
done
