#!/usr/bin/env bash
# The release job's signing script (.github/scripts/release_sign.sh), run
# for real with throwaway keys made here, the way the release job runs it:
# what it signs and sums, what it refuses before writing anything, and that
# nothing of the key is left once it exits. A release it signs must verify
# with ssh-keygen -Y verify for the principal jupynvim-release and the
# namespace jupynvim-release-<tag>, which is what the installer checks; a
# release it cannot sign must fail the job before anything is published.
# Cases R1 to R16; R15 is a pre-release tag (v0.5.0-beta.1): its namespace
# is the whole tag, and the final's tag or a longer pre-release is refused.
# Every case but R16 runs under sh and, where it is installed, dash (the
# release runner's sh). R16 hands what the script signed to the installer's
# own check, verify_sig, with the same allowed signers.
#
#   bash tests/spec/signing/release_sign_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
SCRIPT="$ROOT/.github/scripts/release_sign.sh"

# inside the run dir, which test_env.sh removes too
D="$(mktemp -d "$TMPDIR/jnv_relsign.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
cleanup() { rm -rf "$D"; }
jnv_on_exit cleanup
# no agent: every key here is a file
unset SSH_AUTH_SOCK

fails=0
ok() { echo "ok $1"; }
bad() { echo "FAIL $1${2:+ ($2)}"; fails=$((fails + 1)); }
chk() { if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-}"; fi }

KG="$(command -v ssh-keygen)" || { echo "FAIL ssh-keygen must be on PATH: this spec signs with the real one"; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then SUM="sha256sum"; else SUM="shasum -a 256"; fi
if [ -f "$SCRIPT" ]; then ok "the release job's signing script is there"; else bad "the release job's signing script is there" "$SCRIPT"; fi

# ── keys, allowed signers, a manifest ──────────────────────────────────
mkdir -p "$D/keys"
"$KG" -q -t ed25519 -N '' -C 'release test' -f "$D/keys/release" < /dev/null || { echo "FAIL ssh-keygen -t ed25519"; exit 1; }
"$KG" -q -t ed25519 -N '' -C 'other test' -f "$D/keys/other" < /dev/null || { echo "FAIL ssh-keygen -t ed25519"; exit 1; }
"$KG" -q -t ed25519 -N 'a passphrase' -C 'pass test' -f "$D/keys/pass" < /dev/null || { echo "FAIL ssh-keygen -N"; exit 1; }
FP="$("$KG" -l -f "$D/keys/release.pub" | cut -d' ' -f2)"

# the comment lines the repo's keys/allowed_signers ships with, then the key
ALLOWED="$D/allowed_signers"
grep '^#' "$ROOT/keys/allowed_signers" > "$D/allowed_comments" 2>/dev/null \
  || printf '# Release signing keys for jupynvim.\n' > "$D/allowed_comments"
{ cat "$D/allowed_comments"; printf 'jupynvim-release %s release-test\n' "$(cut -d' ' -f1,2 "$D/keys/release.pub")"; } > "$ALLOWED"

# The first version line counts, as the release workflow and the installer
# read it; a later one (a dependency table) does not.
CARGO="$D/Cargo.toml"
printf '[package]\nname = "jupynvim-core"\nversion = "1.2.3"\nedition = "2021"\n\n[dependencies.x]\nversion = "9.9.9"\n' > "$CARGO"
TAG=v1.2.3
NS="jupynvim-release-$TAG"
# R15: a manifest at a pre-release, its tag, its namespace and the final's
CARGO_BETA="$D/beta/Cargo.toml"
mkdir -p "$D/beta"
printf '[package]\nname = "jupynvim-core"\nversion = "0.5.0-beta.1"\nedition = "2021"\n' > "$CARGO_BETA"
BETA_TAG=v0.5.0-beta.1
BETA_NS=jupynvim-release-v0.5.0-beta.1
FINAL_NS=jupynvim-release-v0.5.0

ASSETS="jupynvim-core-a jupynvim-core-b libjupynvim-c.so"
# A fresh asset dir: the three files, one of them with bytes that are not text.
new_assets() {
  local dir="$D/$1"
  mkdir -p "$dir"
  printf 'core a\n' > "$dir/jupynvim-core-a"
  printf '\000\001\002\377core b\r\n' > "$dir/jupynvim-core-b"
  printf 'a library\n' > "$dir/libjupynvim-c.so"
  printf '%s\n' "$dir"
}
entries() { (cd "$1" && LC_ALL=C ls -A); }
ASSET_LIST="$(printf '%s\n' $ASSETS)"

# sign LABEL SH DIR TAG ALLOWED CARGO KEYMODE: run the script with its own
# TMPDIR ($D/tmp-LABEL, empty), stdout and stderr to $D/LABEL.out and .err;
# KEYMODE is unset, empty, or the path of the key file whose text is the
# secret (the text as $(cat) gives it, so with no trailing newline), or
# nl:PATH for that text with its trailing newline kept.
sign() {
  local label="$1" sh="$2" dir="$3" tag="$4" allowed="$5" cargo="$6" key="$7" text
  mkdir -p "$D/tmp-$label"
  case "$key" in
    unset)
      env -u RELEASE_SIGNING_KEY TMPDIR="$D/tmp-$label" $sh "$SCRIPT" "$dir" "$tag" "$allowed" "$cargo" \
        > "$D/$label.out" 2> "$D/$label.err" < /dev/null ;;
    empty)
      env TMPDIR="$D/tmp-$label" RELEASE_SIGNING_KEY= $sh "$SCRIPT" "$dir" "$tag" "$allowed" "$cargo" \
        > "$D/$label.out" 2> "$D/$label.err" < /dev/null ;;
    nl:*)
      text="$(cat "${key#nl:}"; printf x)"; text="${text%x}"
      env TMPDIR="$D/tmp-$label" RELEASE_SIGNING_KEY="$text" $sh "$SCRIPT" "$dir" "$tag" "$allowed" "$cargo" \
        > "$D/$label.out" 2> "$D/$label.err" < /dev/null ;;
    *)
      env TMPDIR="$D/tmp-$label" RELEASE_SIGNING_KEY="$(cat "$key")" $sh "$SCRIPT" "$dir" "$tag" "$allowed" "$cargo" \
        > "$D/$label.out" 2> "$D/$label.err" < /dev/null ;;
  esac
}
said() { grep -qF -- "$2" "$D/$1.err"; }
err1() { head -n 3 "$D/$1.err" | tr '\n' ' '; }
# a signature of FILE that verifies against ALLOWED for namespace NS
verifies() {
  "$KG" -Y verify -f "$2" -I jupynvim-release -n "$3" -s "$1.sig" < "$1" > /dev/null 2>&1
}
# refused LABEL DIR WANT_ENTRIES NEEDLE: exit 1, NEEDLE on stderr and the
# dir holding exactly what it held before (nothing signed, nothing summed)
refused() {
  local label="$1" dir="$2" want="$3" needle="$4"
  chk "$label exits 1" "$([ "$rc" = 1 ] && echo 0 || echo 1)" "exit $rc: $(err1 "$label")"
  chk "$label says: $needle" "$(said "$label" "$needle" && echo 0 || echo 1)" "$(err1 "$label")"
  chk "$label writes nothing into the dir" "$([ "$(entries "$dir")" = "$want" ] && echo 0 || echo 1)" \
    "$(entries "$dir" | tr '\n' ' ')"
  chk "$label leaves nothing in its TMPDIR" "$([ -z "$(ls -A "$D/tmp-$label")" ] && echo 0 || echo 1)" \
    "$(ls -A "$D/tmp-$label" | tr '\n' ' ')"
}

SHELLS="sh"
command -v dash >/dev/null 2>&1 && SHELLS="sh dash"

# The tools the script runs after it has put the key in its file, by their
# absolute paths, before any stand-in dir goes on PATH.
REAL_SHA256SUM="$(command -v sha256sum 2>/dev/null || true)"
REAL_SHASUM="$(command -v shasum 2>/dev/null || true)"
if [ -n "$REAL_SHA256SUM" ]; then SUM_ONE="\"$REAL_SHA256SUM\""; else SUM_ONE="\"$REAL_SHASUM\" -a 256"; fi
PUB="$(cut -d' ' -f1,2 "$D/keys/release.pub")"
KEY64="$(cut -d' ' -f2 "$D/keys/release.pub")"
HL="$(wc -l < "$D/allowed_comments" | tr -d ' ')"
GOOD_LINE="jupynvim-release $PUB release-test"

# R12: an ssh-keygen whose -Y verify exits 0 without its Good line (silent:
# no output; other: the Good line of another principal); everything else
# goes to the real one.
for v in silent other; do
  mkdir -p "$D/shim-good-$v"
  {
    printf '#!/bin/sh\nprev=\nfor a in "$@"; do\n'
    printf '  if [ "$prev" = -Y ] && [ "$a" = verify ]; then\n'
    [ "$v" = other ] && printf "    echo 'Good \"%s\" signature for someone-else with ED25519 key SHA256:x'\n" "$NS"
    printf '    exit 0\n  fi\n  prev=$a\ndone\nexec "%s" "$@"\n' "$KG"
  } > "$D/shim-good-$v/ssh-keygen"
  chmod +x "$D/shim-good-$v/ssh-keygen"
done
# R13: a sha256sum that sums only its first file
mkdir -p "$D/shim-sums"
printf '#!/bin/sh\nexec %s "$1"\n' "$SUM_ONE" > "$D/shim-sums/sha256sum"
chmod +x "$D/shim-sums/sha256sum"
# R14: a tr whose read of allowed_signers fails (a read error after the
# file passed its -f and -r checks); every other tr goes to the real one
REAL_TR="$(command -v tr)"
mkdir -p "$D/shim-read"
{
  printf '#!/bin/sh\n'
  printf 'if [ "$#" = 2 ] && [ "$1" = %s ] && [ "$2" = %s ]; then\n' "'\\000'" "'\\001'"
  printf '  echo "tr: read error" >&2\n  exit 1\nfi\nexec "%s" "$@"\n' "$REAL_TR"
} > "$D/shim-read/tr"
chmod +x "$D/shim-read/tr"

for SH in $SHELLS; do
  echo "── under $SH"

  # ── R1 a good release ──────────────────────────────────────────────────
  L="R1-$SH"
  dir="$(new_assets "$L")"
  cp -R "$dir" "$D/$L.orig"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  chk "$L: a good release exits 0" "$rc" "exit $rc: $(err1 "$L")"
  want="$(printf '%s\n' $ASSETS SHA256SUMS; for a in $ASSETS SHA256SUMS; do printf '%s.sig\n' "$a"; done)"
  want="$(printf '%s\n' "$want" | LC_ALL=C sort)"
  chk "$L: the dir then holds the assets, SHA256SUMS and a .sig for each" \
    "$([ "$(entries "$dir")" = "$want" ] && echo 0 || echo 1)" "$(entries "$dir" | tr '\n' ' ')"
  sums="$(cd "$D/$L.orig" && $SUM $ASSETS)"
  chk "$L: SHA256SUMS lists exactly the three assets with their real hashes" \
    "$([ "$(cat "$dir/SHA256SUMS" 2>/dev/null)" = "$sums" ] && echo 0 || echo 1)" \
    "$(tr '\n' '|' < "$dir/SHA256SUMS" 2>/dev/null)"
  n_ok=0; n_old=0; n_armor=0
  for a in $ASSETS SHA256SUMS; do
    verifies "$dir/$a" "$ALLOWED" "$NS" && n_ok=$((n_ok + 1))
    verifies "$dir/$a" "$ALLOWED" "jupynvim-release-v1.2.2" && n_old=$((n_old + 1))
    [ "$(head -n 1 "$dir/$a.sig" 2>/dev/null)" = "-----BEGIN SSH SIGNATURE-----" ] && n_armor=$((n_armor + 1))
  done
  chk "$L: all 4 signatures verify for jupynvim-release in $NS" "$([ "$n_ok" = 4 ] && echo 0 || echo 1)" "$n_ok of 4"
  chk "$L: none verifies for another release's namespace (jupynvim-release-v1.2.2)" \
    "$([ "$n_old" = 0 ] && echo 0 || echo 1)" "$n_old of 4"
  chk "$L: each is an armored SSH signature" "$([ "$n_armor" = 4 ] && echo 0 || echo 1)" "$n_armor of 4"
  same=0
  for a in $ASSETS; do cmp -s "$dir/$a" "$D/$L.orig/$a" || same=1; done
  chk "$L: the assets are left byte for byte as they were" "$same"
  last="$(tail -n 1 "$D/$L.out")"
  chk "$L: it names what it signed and the key's fingerprint" \
    "$([ "$last" = "release_sign: signed 4 files for $TAG with $FP" ] && echo 0 || echo 1)" "$last"
  # R9: the key went into a dir of its own under the TMPDIR it was given,
  # and that dir is gone
  chk "R9-$SH: nothing is left in the TMPDIR after a good release" \
    "$([ -z "$(ls -A "$D/tmp-$L")" ] && echo 0 || echo 1)" "$(ls -A "$D/tmp-$L" | tr '\n' ' ')"

  # ── R1rel the paths the release job passes: relative, from the repo root ─
  # The script changes into the asset dir to sum it, so it must resolve the
  # other two paths first.
  L="R1rel-$SH"
  dir="$(new_assets "$L")"
  mkdir -p "$D/tmp-$L"
  (cd "$D" && env TMPDIR="$D/tmp-$L" RELEASE_SIGNING_KEY="$(cat "$D/keys/release")" \
    $SH "$SCRIPT" "$L" "$TAG" allowed_signers Cargo.toml > "$D/$L.out" 2> "$D/$L.err" < /dev/null); rc=$?
  chk "$L: relative paths, as the release job passes them, sign too" "$rc" "exit $rc: $(err1 "$L")"
  n_ok=0
  for a in $ASSETS SHA256SUMS; do verifies "$dir/$a" "$ALLOWED" "$NS" && n_ok=$((n_ok + 1)); done
  chk "$L: and its 4 signatures verify" "$([ "$n_ok" = 4 ] && echo 0 || echo 1)" "$n_ok of 4"
  chk "$L: and its SHA256SUMS names the files as they are in the dir" \
    "$([ "$(cat "$dir/SHA256SUMS" 2>/dev/null)" = "$sums" ] && echo 0 || echo 1)" "$(tr '\n' '|' < "$dir/SHA256SUMS" 2>/dev/null)"

  # ── R1b the key text with its trailing newline (a secret set from a file) ─
  L="R1b-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "nl:$D/keys/release"; rc=$?
  chk "$L: a key text that ends in a newline signs too" "$rc" "exit $rc: $(err1 "$L")"
  n_ok=0
  for a in $ASSETS SHA256SUMS; do verifies "$dir/$a" "$ALLOWED" "$NS" && n_ok=$((n_ok + 1)); done
  chk "$L: and its 4 signatures verify" "$([ "$n_ok" = 4 ] && echo 0 || echo 1)" "$n_ok of 4"

  # ── R2 no key ──────────────────────────────────────────────────────────
  for mode in unset empty; do
    L="R2-$mode-$SH"
    dir="$(new_assets "$L")"
    sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$mode"; rc=$?
    refused "$L" "$dir" "$ASSET_LIST" "release_sign: RELEASE_SIGNING_KEY is not set (the release environment's secret)"
  done

  # ── R3 a key with a passphrase (CI signs unattended) ───────────────────
  L="R3-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/pass"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "is not an OpenSSH private key without a passphrase"
  # R9 for a key it refused: its dir is gone too
  chk "R9-$SH: nothing is left in the TMPDIR after a refused key" \
    "$([ -z "$(ls -A "$D/tmp-$L")" ] && echo 0 || echo 1)" "$(ls -A "$D/tmp-$L" | tr '\n' ' ')"

  # ── R3b text that is no private key at all (the public line) ───────────
  L="R3b-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release.pub"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "is not an OpenSSH private key without a passphrase"

  # ── R4 a key the allowed signers do not list ───────────────────────────
  # It fails the job: a release whose key the installer would refuse never
  # goes out. It is refused before anything is written: no SHA256SUMS and
  # no .sig in the dir, so a half-signed dir never exists.
  L="R4-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/other"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "does not verify against $ALLOWED: RELEASE_SIGNING_KEY is not the key listed there"

  # ── R5 a tag that is not the manifest's version ────────────────────────
  L="R5-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" v1.2.4 "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "tag v1.2.4 is not v1.2.3"

  # ── R6 allowed signers with no key line ────────────────────────────────
  L="R6-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" "$TAG" "$D/allowed_comments" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "lists no jupynvim-release key"

  # ── R7 a dir that already has a signature, or SHA256SUMS ───────────────
  # ssh-keygen -Y sign keeps an existing .sig and exits 0 (it asks to
  # overwrite, and stdin is /dev/null): an old signature must never pass
  # for a new one.
  L="R7-$SH"
  dir="$(new_assets "$L")"
  printf 'an old signature\n' > "$dir/jupynvim-core-a.sig"
  cp "$dir/jupynvim-core-a.sig" "$D/$L.oldsig"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS jupynvim-core-a.sig | LC_ALL=C sort)" \
    "already has jupynvim-core-a.sig; sign a fresh directory"
  chk "$L: the old signature is left byte for byte" "$(cmp -s "$dir/jupynvim-core-a.sig" "$D/$L.oldsig" && echo 0 || echo 1)"
  L="R7b-$SH"
  dir="$(new_assets "$L")"
  printf 'old sums\n' > "$dir/SHA256SUMS"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS SHA256SUMS | LC_ALL=C sort)" "already has SHA256SUMS; sign a fresh directory"
  chk "$L: the old SHA256SUMS is left as it was" "$([ "$(cat "$dir/SHA256SUMS")" = "old sums" ] && echo 0 || echo 1)"

  # ── R8 entries that are not a plain file with a safe name ──────────────
  L="R8-$SH"
  dir="$(new_assets "$L")"
  printf 'x\n' > "$dir/jupynvim core x"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS 'jupynvim core x' | LC_ALL=C sort)" "jupynvim core x"
  L="R8-lead-$SH"
  dir="$(new_assets "$L")"
  printf 'x\n' > "$dir/-n"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS -n | LC_ALL=C sort)" "is not a safe file name"
  L="R8-hidden-$SH"
  dir="$(new_assets "$L")"
  printf 'x\n' > "$dir/.hidden"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS .hidden | LC_ALL=C sort)" ".hidden"
  L="R8-subdir-$SH"
  dir="$(new_assets "$L")"
  mkdir "$dir/sub"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS sub | LC_ALL=C sort)" "is not a plain file"
  L="R8-link-$SH"
  dir="$(new_assets "$L")"
  ln -s jupynvim-core-a "$dir/jupynvim-core-l"
  sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$(printf '%s\n' $ASSETS jupynvim-core-l | LC_ALL=C sort)" "is not a plain file"
  L="R8-empty-$SH"
  mkdir -p "$D/$L"
  sign "$L" "$SH" "$D/$L" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$D/$L" "" "has no assets"

  # ── the arguments ──────────────────────────────────────────────────────
  L="Rargs-$SH"
  mkdir -p "$D/tmp-$L"
  env TMPDIR="$D/tmp-$L" RELEASE_SIGNING_KEY="$(cat "$D/keys/release")" $SH "$SCRIPT" "$D/R1-$SH" "$TAG" "$ALLOWED" \
    > "$D/$L.out" 2> "$D/$L.err" < /dev/null; rc=$?
  chk "$L: three arguments exit 1" "$([ "$rc" = 1 ] && echo 0 || echo 1)" "exit $rc"
  chk "$L: with the usage" "$(said "$L" "usage: " && echo 0 || echo 1)" "$(err1 "$L")"

  # ── R9b the key reaches no tool's environment ──────────────────────────
  # Stand-ins for the tools the script runs once the key is in its file
  # note each call, and any call that has RELEASE_SIGNING_KEY in its
  # environment, then run the real tool.
  L="R9b-$SH"
  W="$D/shim-env-$SH"
  mkdir -p "$W"
  for t in ssh-keygen:"$KG" sha256sum:"$REAL_SHA256SUM" shasum:"$REAL_SHASUM"; do
    [ -n "${t#*:}" ] || continue
    printf '#!/bin/sh\necho "$0" >> "%s"\n[ -z "${RELEASE_SIGNING_KEY+x}" ] || echo "$0" >> "%s"\nexec "%s" "$@"\n' \
      "$D/calls-$SH" "$D/leak-$SH" "${t#*:}" > "$W/${t%%:*}"
    chmod +x "$W/${t%%:*}"
  done
  dir="$(new_assets "$L")"
  PATH="$W:$PATH" sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  chk "$L: a good release through the noting tools exits 0" "$rc" "exit $rc: $(err1 "$L")"
  chk "$L: the noting ssh-keygen and sums tool did run" \
    "$(grep -q '/ssh-keygen$' "$D/calls-$SH" 2>/dev/null && grep -q 'sum$' "$D/calls-$SH" && echo 0 || echo 1)" \
    "$(sort -u "$D/calls-$SH" 2>/dev/null | tr '\n' ' ')"
  chk "$L: none of them had RELEASE_SIGNING_KEY in its environment" \
    "$([ ! -e "$D/leak-$SH" ] && echo 0 || echo 1)" "$(sort -u "$D/leak-$SH" 2>/dev/null | tr '\n' ' ')"

  # ── R10 the signing key's line has an option ───────────────────────────
  # Some ssh-keygen versions (OpenSSH 8.4, for one) skip a line with an
  # option, so the key that signs needs a line without one.
  L="R10-$SH"
  dir="$(new_assets "$L")"
  { cat "$D/allowed_comments"; printf 'jupynvim-release valid-before="20991231" %s release-test\n' "$PUB"; } > "$D/allowed-$L"
  sign "$L" "$SH" "$dir" "$TAG" "$D/allowed-$L" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "has an option"
  # a retired key with an option and the signing key on a plain line sign
  L="R10b-$SH"
  dir="$(new_assets "$L")"
  { cat "$D/allowed_comments"
    printf 'jupynvim-release valid-before="20000101" %s retired\n' "$(cut -d' ' -f1,2 "$D/keys/other.pub")"
    printf '%s\n' "$GOOD_LINE"; } > "$D/allowed-$L"
  sign "$L" "$SH" "$dir" "$TAG" "$D/allowed-$L" "$CARGO" "$D/keys/release"; rc=$?
  chk "$L: a retired key with an option and the signing key on a plain line sign" "$rc" "exit $rc: $(err1 "$L")"

  # ── R11 allowed_signers the installer refuses ──────────────────────────
  # The release job checks the file by the installer's own rules: a key file
  # every install would refuse fails the job before anything is signed.
  for v in laptop crlf star cert rsa; do
    L="R11-$v-$SH"
    f="$D/allowed-$L"
    n=$((HL + 2))
    case "$v" in
      laptop) n=$((HL + 1)); { cat "$D/allowed_comments"; printf '%s (laptop)\n' "$GOOD_LINE"; } > "$f" ;;
      crlf) n=$((HL + 1)); { cat "$D/allowed_comments"; printf '%s\r\n' "$GOOD_LINE"; } > "$f" ;;
      star) { cat "$D/allowed_comments"; printf '%s\n* ssh-ed25519 %s\n' "$GOOD_LINE" "$KEY64"; } > "$f" ;;
      cert) { cat "$D/allowed_comments"; printf '%s\ncert-authority jupynvim-release ssh-ed25519 %s\n' "$GOOD_LINE" "$KEY64"; } > "$f" ;;
      rsa) { cat "$D/allowed_comments"; printf '%s\njupynvim-release ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDxW2r\n' "$GOOD_LINE"; } > "$f" ;;
    esac
    dir="$(new_assets "$L")"
    sign "$L" "$SH" "$dir" "$TAG" "$f" "$CARGO" "$D/keys/release"; rc=$?
    refused "$L" "$dir" "$ASSET_LIST" "$f line $n: "
  done

  # ── R12 a verify that exits 0 without its Good line ────────────────────
  for v in silent other; do
    L="R12-$v-$SH"
    dir="$(new_assets "$L")"
    PATH="$D/shim-good-$v:$PATH" sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
    chk "$L: a verify that exits 0 without the Good line for jupynvim-release exits 1" \
      "$([ "$rc" = 1 ] && echo 0 || echo 1)" "exit $rc: $(err1 "$L")"
    chk "$L: it says the signature does not verify (no Good line)" \
      "$(said "$L" "does not verify against $ALLOWED (no Good line for jupynvim-release from ssh-keygen -Y verify)" && echo 0 || echo 1)" "$(err1 "$L")"
  done

  # ── R13 a sums tool that drops a line ──────────────────────────────────
  L="R13-$SH"
  dir="$(new_assets "$L")"
  PATH="$D/shim-sums:$PATH" sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  chk "$L: a SHA256SUMS short of an asset exits 1" "$([ "$rc" = 1 ] && echo 0 || echo 1)" "exit $rc: $(err1 "$L")"
  chk "$L: it says so" "$(said "$L" "SHA256SUMS has 1 lines for 3 assets" && echo 0 || echo 1)" "$(err1 "$L")"
  chk "$L: and signs nothing" "$(entries "$dir" | grep -q '\.sig$' && echo 1 || echo 0)" "$(entries "$dir" | tr '\n' ' ')"

  # ── R14 a read of allowed_signers that fails ───────────────────────────
  # It says it cannot read the file, not that the file lists no key.
  L="R14-$SH"
  dir="$(new_assets "$L")"
  PATH="$D/shim-read:$PATH" sign "$L" "$SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
  refused "$L" "$dir" "$ASSET_LIST" "release_sign: cannot read $ALLOWED"
  chk "$L: and does not say the file lists no key" "$(said "$L" "lists no" && echo 1 || echo 0)" "$(err1 "$L")"
  L="R14-check-$SH"
  PATH="$D/shim-read:$PATH" $SH "$SCRIPT" --check-allowed "$ALLOWED" > "$D/$L.out" 2> "$D/$L.err" < /dev/null; rc=$?
  chk "$L: --check-allowed with a read that fails exits 1" "$([ "$rc" = 1 ] && echo 0 || echo 1)" "exit $rc: $(err1 "$L")"
  chk "$L: and its last word is that it cannot read the file" \
    "$([ "$(tail -n 1 "$D/$L.err")" = "release_sign: cannot read $ALLOWED" ] && echo 0 || echo 1)" "$(err1 "$L")"

  # ── R15 a pre-release tag ──────────────────────────────────────────────
  # A manifest at 0.5.0-beta.1 signs for the tag v0.5.0-beta.1 in the
  # namespace of the whole tag, never the final release's; the final's tag
  # and a longer pre-release are refused before anything is written.
  L="R15-$SH"
  dir="$(new_assets "$L")"
  sign "$L" "$SH" "$dir" "$BETA_TAG" "$ALLOWED" "$CARGO_BETA" "$D/keys/release"; rc=$?
  chk "$L: tag $BETA_TAG with the manifest at 0.5.0-beta.1 exits 0" "$rc" "exit $rc: $(err1 "$L")"
  last="$(tail -n 1 "$D/$L.out")"
  chk "$L: it names the pre-release it signed and the key's fingerprint" \
    "$([ "$last" = "release_sign: signed 4 files for $BETA_TAG with $FP" ] && echo 0 || echo 1)" "$last"
  n_ok=0; n_final=0
  for a in $ASSETS SHA256SUMS; do
    verifies "$dir/$a" "$ALLOWED" "$BETA_NS" && n_ok=$((n_ok + 1))
    verifies "$dir/$a" "$ALLOWED" "$FINAL_NS" && n_final=$((n_final + 1))
  done
  chk "$L: all 4 signatures verify for jupynvim-release in $BETA_NS" "$([ "$n_ok" = 4 ] && echo 0 || echo 1)" "$n_ok of 4"
  chk "$L: none verifies in the final release's namespace ($FINAL_NS)" \
    "$([ "$n_final" = 0 ] && echo 0 || echo 1)" "$n_final of 4"
  for t in v0.5.0:final v0.5.0-beta.10:beta10; do
    L="R15-${t#*:}-$SH"
    dir="$(new_assets "$L")"
    sign "$L" "$SH" "$dir" "${t%%:*}" "$ALLOWED" "$CARGO_BETA" "$D/keys/release"; rc=$?
    refused "$L" "$dir" "$ASSET_LIST" "tag ${t%%:*} is not $BETA_TAG"
  done
done

# ── R9 where the key was, while it signed ──────────────────────────────
# An ssh-keygen in front of the real one notes each -f file: the private
# key must be a 0600 file in a 0700 dir of its own under the TMPDIR the
# script was given, and gone (with its dir) once the script exits.
mkdir -p "$D/shim"
cat > "$D/shim/ssh-keygen" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
  if [ "\$prev" = -f ]; then
    printf '%s|%s|%s\n' "\$a" "\$(ls -ld "\$(dirname "\$a")" | cut -c1-10)" "\$(ls -l "\$a" | cut -c1-10)" >> "$D/shim.log"
  fi
  prev=\$a
done
exec "$KG" "\$@"
EOF
chmod +x "$D/shim/ssh-keygen"
L="R9-where"
dir="$(new_assets "$L")"
PATH="$D/shim:$PATH" sign "$L" sh "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
chk "$L: a good release through the noting ssh-keygen exits 0" "$rc" "exit $rc: $(err1 "$L")"
keyline="$(grep '/key|' "$D/shim.log" 2>/dev/null | head -n 1)"
keyfile="${keyline%%|*}"
case "$keyfile" in
  "$D/tmp-$L/"?*/key) inside=0 ;;
  *) inside=1 ;;
esac
chk "$L: the key was a file in a dir of its own under the TMPDIR it was given" "$inside" "${keyline:-no -f .../key seen}"
chk "$L: that dir was 0700 and the key 0600" \
  "$([ "$(printf '%s' "$keyline" | cut -d'|' -f2,3)" = "drwx------|-rw-------" ] && echo 0 || echo 1)" "$keyline"
chk "$L: both are gone once it exits" \
  "$([ -n "$keyfile" ] && [ ! -e "$keyfile" ] && [ ! -e "$(dirname "$keyfile")" ] && [ -z "$(ls -A "$D/tmp-$L")" ] && echo 0 || echo 1)" \
  "$(ls -A "$D/tmp-$L" | tr '\n' ' ')"

# ── R9 a run cut short by a signal ─────────────────────────────────────
# A cancelled job sends INT, then TERM; a closed session sends HUP. An
# ssh-keygen in front of the real one sends the signal to the script when
# it is asked to sign (the key is on disk by then): the script must exit
# with 128 plus the signal's number and still remove the key's dir.
# The script starts as the release job starts it, with INT, HUP and TERM at
# their default actions, however this spec was started: a background job
# of a non-interactive shell (tests/run_concurrent.sh starts each copy's
# suite so) inherits INT ignored, nohup inherits HUP ignored, and a shell
# cannot trap a signal that was ignored when it started. jnv-sigdefault
# sets the three back to their defaults and runs its arguments.
mkdir -p "$D/shim-sig"
cat > "$D/shim-sig/ssh-keygen" <<SHIM
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = sign ]; then kill -"\$JNV_SIG" "\$PPID"; exit 1; fi
done
exec "$KG" "\$@"
SHIM
chmod +x "$D/shim-sig/ssh-keygen"
cat > "$D/shim-sig/jnv-sigdefault" <<'SHIM'
#!/usr/bin/env perl
$SIG{$_} = 'DEFAULT' for qw(INT HUP TERM);
exec { $ARGV[0] } @ARGV or exit 127;
SHIM
chmod +x "$D/shim-sig/jnv-sigdefault"
for SH in $SHELLS; do
  for sig in INT:130 TERM:143 HUP:129; do
    L="R9-${sig%%:*}-$SH"
    dir="$(new_assets "$L")"
    JNV_SIG="${sig%%:*}" PATH="$D/shim-sig:$PATH" sign "$L" "jnv-sigdefault $SH" "$dir" "$TAG" "$ALLOWED" "$CARGO" "$D/keys/release"; rc=$?
    chk "$L: a $SH script sent ${sig%%:*} while it signs exits ${sig#*:}" "$([ "$rc" = "${sig#*:}" ] && echo 0 || echo 1)" \
      "exit $rc: $(err1 "$L")"
    chk "$L: and leaves nothing in its TMPDIR" "$([ -z "$(ls -A "$D/tmp-$L")" ] && echo 0 || echo 1)" \
      "$(ls -A "$D/tmp-$L" | tr '\n' ' ')"
  done
done

# ── R16 the installer takes what the script signed ─────────────────────
SIGNED="$D/R1-$(printf '%s\n' $SHELLS | head -n 1)"
mkdir -p "$D/plug/keys"
cp "$ALLOWED" "$D/plug/keys/allowed_signers"
cat > "$D/verify.lua" <<LUA
package.path = "$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;" .. package.path
local Install = require("jupynvim.backend.install")
for _, a in ipairs(vim.split("$ASSETS", " ")) do
  local file = "$SIGNED/" .. a
  for label, tag in pairs({ this = "$TAG", other = "v1.2.2" }) do
    local ok, _, kind = Install.verify_sig(file, file .. ".sig", tag, "$D/plug")
    io.write(("%s %s %s %s\n"):format(label, a, tostring(ok), tostring(kind)))
  end
end
LUA
checked="$(nvim --headless -u NONE -l "$D/verify.lua" 2>&1)"
n_ok="$(printf '%s\n' "$checked" | grep -c '^this .* true nil$')"
n_bad="$(printf '%s\n' "$checked" | grep -c '^other .* false bad$')"
chk "R16: verify_sig takes all 3 assets the script signed, for their tag" "$([ "$n_ok" = 3 ] && echo 0 || echo 1)" "$checked"
chk "R16: and refuses all 3 for another tag" "$([ "$n_bad" = 3 ] && echo 0 || echo 1)" "$checked"

# Nothing of the key in any output, asset dir or TMPDIR: no line of the
# private key's base64 appears anywhere the script wrote.
grep -v -- '-----' "$D/keys/release" > "$D/keys/release.lines"
leaks="$(grep -rlF -f "$D/keys/release.lines" "$D" 2>/dev/null | grep -v "^$D/keys/" | grep -v "^$D/shim" || true)"
chk "R9: no line of the private key is left in an output, an asset dir or a TMPDIR" \
  "$([ -z "$leaks" ] && echo 0 || echo 1)" "$leaks"

if [ "$fails" = 0 ]; then
  echo "ALL RELEASE SIGNING CHECKS PASSED"
  exit 0
fi
echo "$fails RELEASE SIGNING CHECKS FAILED"
exit 1
