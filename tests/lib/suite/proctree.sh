# shellcheck shell=bash
# Process trees by pid, for scripts that stop what they started.
# Bash 3.2 compatible; needs only ps and awk; reads no run state.
#
#   jnv_proc_tree PID...    the PIDs that run and every process under them,
#                           one pid per line
#   jnv_proc_starts PID...  "pid start" for each PID still running; the
#                           start (ps lstart, C locale, UTC) tells a pid
#                           used again from the process it was
#   jnv_proc_forest PID...  for each PID that runs, the line "PID PID" and
#                           then "PID CHILD" for each process under it (any
#                           depth), from one listing; a PID that does not
#                           run prints nothing, and a process under two of
#                           the PIDs is printed under the first

jnv_proc_tree() {
  ps -A -o pid=,ppid= | awk -v roots="$*" '
    BEGIN { n = split(roots, r, " "); for (i = 1; i <= n; i++) want[r[i]] = 1 }
    { kids[$2] = kids[$2] " " $1; seen[$1] = 1 }
    END {
      n = 0
      for (p in want) if (p in seen) { q[++n] = p; got[p] = 1 }
      for (i = 1; i <= n; i++) {
        m = split(kids[q[i]], k, " ")
        for (j = 1; j <= m; j++) if (!(k[j] in got)) { got[k[j]] = 1; q[++n] = k[j] }
      }
      for (i = 1; i <= n; i++) print q[i]
    }'
}

jnv_proc_starts() {
  [ "$#" -gt 0 ] || return 0
  LC_ALL=C TZ=UTC0 ps -o pid=,lstart= -p "$(echo "$@" | tr ' ' ',')" 2>/dev/null \
    | awk '{ $1 = $1; print }'
}

jnv_proc_forest() {
  ps -A -o pid=,ppid= | awk -v roots="$*" '
    BEGIN { n = split(roots, r, " ") }
    { kids[$2] = kids[$2] " " $1; seen[$1] = 1 }
    END {
      for (i = 1; i <= n; i++) {
        root = r[i]
        if (!(root in seen) || (root in got)) continue
        got[root] = 1
        print root, root
        q[1] = root
        m = 1
        for (a = 1; a <= m; a++) {
          c = split(kids[q[a]], k, " ")
          for (j = 1; j <= c; j++) if (!(k[j] in got)) { got[k[j]] = 1; q[++m] = k[j]; print root, k[j] }
        }
      }
    }'
}
