#!/usr/bin/env bash
# The files a copy of a checkout holds, for tests/ci/container.sh and anything
# else that copies the checkout for a test:
#
#   bash tests/ci/tree_files.sh ROOT [OUTREL]
#
# Prints the files and symbolic links of ROOT that a copy holds, as paths
# relative to ROOT, each once and each ended by a NUL byte (a name can hold any
# other byte). Two sources, in this order:
#
#   1. ROOT/.git is there (a folder or a gitfile): the list git itself makes,
#      `git ls-files --cached --others --exclude-standard`, so every exclude of
#      the person's git applies (the .gitignore files, .git/info/exclude,
#      core.excludesFile or git's default excludes file) and a tracked file
#      stays whatever the excludes say. It is the list of what `git add -A`
#      would stage and of tests/audit/layout_audit.py.
#   2. No ROOT/.git, or a git that cannot use it (said on stderr): the .gitignore
#      files alone, read by an empty repository made with no templates, with
#      core.excludesFile off, so nothing of this machine's git changes the list.
#
# Both leave out what is not a file or a symbolic link on disk (a tracked file
# that was deleted, a folder, a nested repository), every top-level ci-out-*
# (other runs' logs), and, when OUTREL names this run's logs folder relative to
# ROOT (. for ROOT itself), its steps.log and jupynvim-ci-logs. The second
# source also leaves out the top-level dot entries but .github and .gitignore.
# The caller's repository-local git variables (GIT_DIR and the like) are not
# used, and no repository above ROOT is looked at. The last line on stderr says
# what was listed: `tree_files: N files, git's list of ROOT` or `tree_files: N
# files, the .gitignore files alone of ROOT`.
#
# Exit 0, 1 when the files cannot be listed, 2 on wrong arguments. A temporary
# folder is made under TMPDIR (the home folder when TMPDIR is empty or unset)
# and removed at the end, also when INT, TERM or HUP ends the script. Plain
# bash, also the 3.2 of macOS.
set -u
case "$#" in 1|2) ;; *) echo "usage: tree_files.sh ROOT [OUTREL]" >&2; exit 2 ;; esac
ROOT="$(CDPATH='' cd -- "$1" 2>/dev/null && pwd -P)" || { echo "tree_files: cannot enter $1" >&2; exit 1; }
OUTREL="${2:-}"
[ -n "${TMPDIR:-}" ] || TMPDIR="${HOME:-}"
[ -n "$TMPDIR" ] || { echo "tree_files: neither TMPDIR nor HOME names a folder for the temporary files" >&2; exit 1; }
TMP="$(mktemp -d "$TMPDIR/tree_files.XXXXXX")" || { echo "tree_files: cannot make a temporary folder" >&2; exit 1; }
cleanup() { rm -rf "$TMP"; }
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# the first line of FILE that is not empty
first_line() {
  local l
  while IFS= read -r l; do
    if [ -n "$l" ]; then printf '%s' "$l"; return; fi
  done < "$1"
}

# the list of ROOT on stdout; 1 when none can be made
list_root() {
  local v via="" bare="" n=0 prev="" p rc
  for v in $(git rev-parse --local-env-vars 2>/dev/null); do unset "$v"; done
  GIT_CEILING_DIRECTORIES="$(dirname "$ROOT")"
  export GIT_CEILING_DIRECTORIES
  if [ -e "$ROOT/.git" ] || [ -L "$ROOT/.git" ]; then
    if git -C "$ROOT" -c core.fsmonitor=false ls-files -z --cached --others --exclude-standard > "$TMP/list" 2> "$TMP/err"; then
      via="git's list of"
    else
      rc=$?
      echo "tree_files: git ls-files failed in $ROOT (exit $rc: $(first_line "$TMP/err")); listing by the .gitignore files alone" >&2
    fi
  fi
  if [ -z "$via" ]; then
    if mkdir "$TMP/tpl" \
      && git init -q --bare --template="$TMP/tpl" "$TMP/g" > /dev/null 2> "$TMP/err" \
      && git --git-dir="$TMP/g" --work-tree="$ROOT" -c core.fsmonitor=false -c core.excludesFile=/dev/null \
        ls-files -z --others --exclude-standard > "$TMP/list" 2> "$TMP/err"; then
      via="the .gitignore files alone of"
      bare=1
    else
      echo "tree_files: cannot list $ROOT: $(first_line "$TMP/err")" >&2
      return 1
    fi
  fi
  while IFS= read -r -d '' p; do
    # an unmerged path comes once for each of its stages
    if [ "$p" = "$prev" ]; then continue; fi
    prev="$p"
    case "$p" in ci-out-*) continue ;; esac
    case "$OUTREL" in
      .) case "$p" in steps.log|jupynvim-ci-logs|jupynvim-ci-logs/*) continue ;; esac ;;
      *) case "$p" in "$OUTREL/steps.log"|"$OUTREL/jupynvim-ci-logs"|"$OUTREL/jupynvim-ci-logs/"*) continue ;; esac ;;
    esac
    if [ -n "$bare" ]; then
      case "$p" in
        .github|.github/*|.gitignore) ;;
        .*) continue ;;
      esac
    fi
    if [ -L "$ROOT/$p" ] || [ -f "$ROOT/$p" ]; then
      printf '%s\0' "$p"
      n=$((n + 1))
    fi
  done < "$TMP/list"
  echo "tree_files: $n files, $via $ROOT" >&2
}

list_root
status=$?
cleanup
exit "$status"
