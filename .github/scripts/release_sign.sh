#!/bin/sh
# Sign a release's assets, and check every signature before anything is
# published.
#
#   RELEASE_SIGNING_KEY=<key text> sh .github/scripts/release_sign.sh \
#     DIR TAG ALLOWED_SIGNERS CARGO_TOML
#   sh .github/scripts/release_sign.sh --check-allowed FILE
#
# Every file in DIR is a release asset. This checks ALLOWED_SIGNERS (the
# repo's keys/allowed_signers) by the installer's own rules, then writes
# DIR/SHA256SUMS over the assets, then <file>.sig for each asset and for
# SHA256SUMS, made with ssh-keygen -Y sign for the namespace
# jupynvim-release-TAG, and verifies each one against ALLOWED_SIGNERS for
# the principal jupynvim-release, which is what the installer checks: a
# release the installer would refuse fails here instead. A key that
# ALLOWED_SIGNERS does not list, or lists only with an option, is refused
# before anything is written. The line of the signing key must have no
# option (some ssh-keygen versions skip such a line). TAG must be v and the
# first version line of CARGO_TOML.
# RELEASE_SIGNING_KEY is an OpenSSH private key without a passphrase; it
# goes to a 0600 file in a fresh 0700 dir under TMPDIR, removed when this
# exits. With --check-allowed it only checks FILE by those rules and exits
# 0 when the installer would take it.
#
# Any failure prints "release_sign: <why>" on stderr and exits 1. The
# release workflow's signing step and tests/spec/signing/release_sign_spec.sh run this.

set -u
LC_ALL=C
export LC_ALL
# the key is a file: never ask an agent
unset SSH_AUTH_SOCK

PRINCIPAL=jupynvim-release

die() {
  printf 'release_sign: %s\n' "$*" >&2
  exit 1
}

# check_allowed FILE NAME: FILE by the rules the installer reads
# keys/allowed_signers with (install.lua's allowed_signers and
# _signer_line_ok), or die naming NAME and the first line it refuses.
# Blank lines and comments are skipped; every other line must be printable
# ASCII with single spaces, the principal jupynvim-release, no option but
# valid-before and valid-after (digits and Z), an ssh-ed25519 key, and a
# comment of plain words; and at least one such line must be there.
check_allowed() {
  # Read once, checked, and judge exactly what was read (a pipe would give
  # awk's status, not the read's). A NUL byte goes in as another byte that
  # is not printable ASCII, as the installer reads it (some awks end the
  # line at a NUL); losing the trailing newlines loses only blank lines.
  ca_text=$(tr '\000' '\001' < "$1") || die "cannot read $2"
  ca=$(printf '%s\n' "$ca_text" | awk -v p="$PRINCIPAL" '
    function no(why) { if (!out) out = "line " NR ": " why; exit }
    /^[ \t]*$/ || /^[ \t]*#/ { next }
    {
      keys++
      if ($0 ~ /[^ -~]/) no("a tab or a character other than printable ASCII")
      if ($0 ~ /  / || $0 ~ /^ / || $0 ~ / $/) no("the fields are not separated by single spaces")
      n = split($0, f, " ")
      if (f[1] != p) no("the principal is " f[1] ", not " p)
      i = 2
      if (n >= 2 && f[2] != "ssh-ed25519" && f[2] !~ /^ssh-/ && f[2] !~ /^ecdsa-/ && f[2] !~ /^sk-/) {
        m = split(f[2], o, ",")
        for (k = 1; k <= m; k++)
          if (o[k] !~ /^valid-before="[0-9Z]+"$/ && o[k] !~ /^valid-after="[0-9Z]+"$/)
            no("the option " o[k] " is not allowed (only valid-before and valid-after are)")
        i = 3
      }
      if (i > n) no("no key")
      if (f[i] != "ssh-ed25519") no("only ssh-ed25519 keys are allowed, not " f[i])
      if (i + 1 > n) no("no key")
      key = f[i + 1]
      if (length(key) != 68 || substr(key, 1, 20) != "AAAAC3NzaC1lZDI1NTE5" || key !~ "^[A-Za-z0-9+/]+=*$")
        no("the key is not an ssh-ed25519 public key")
      for (j = i + 2; j <= n; j++)
        if (f[j] !~ "^[A-Za-z0-9._@:-]+$")
          no("the comment word " f[j] " has a character other than letters, digits and . _ @ : -")
    }
    END { print (out ? out : (keys ? "ok" : "none")) }
  ') || die "awk could not check $2"
  case "$ca" in
    ok) ;;
    none) die "$2 lists no $PRINCIPAL key (a line \"$PRINCIPAL ssh-ed25519 <key>\")" ;;
    *) die "$2 $ca" ;;
  esac
}

# ── 1. arguments and tools ───────────────────────────────────────────────
if [ "$#" -eq 2 ] && [ "$1" = "--check-allowed" ]; then
  { [ -f "$2" ] && [ -r "$2" ]; } || die "cannot read $2"
  check_allowed "$2" "$2"
  exit 0
fi
[ "$#" -eq 4 ] || die "usage: RELEASE_SIGNING_KEY=<key> sh release_sign.sh DIR TAG ALLOWED_SIGNERS CARGO_TOML, or sh release_sign.sh --check-allowed FILE"
[ -n "${RELEASE_SIGNING_KEY:-}" ] || die "RELEASE_SIGNING_KEY is not set (the release environment's secret)"
command -v ssh-keygen > /dev/null 2>&1 || die "ssh-keygen is not on PATH"
if command -v sha256sum > /dev/null 2>&1; then
  sums() { sha256sum "$@"; }
elif command -v shasum > /dev/null 2>&1; then
  sums() { shasum -a 256 "$@"; }
else
  die "neither sha256sum nor shasum is on PATH"
fi

# ── 2. absolute paths, before the cd into DIR ────────────────────────────
abs() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$(pwd -P)" "$1" ;;
  esac
}
# the names as given, for the messages (the positional parameters are
# reused for the asset list below)
dir_name=$1
allowed_name=$3
cargo_name=$4
dir=$(abs "$1")
tag=$2
allowed=$(abs "$3")
cargo=$(abs "$4")
[ -d "$dir" ] || die "$dir_name is not a directory"
{ [ -f "$allowed" ] && [ -r "$allowed" ]; } || die "cannot read $allowed_name"
{ [ -f "$cargo" ] && [ -r "$cargo" ]; } || die "cannot read $cargo_name"

# ── 3. the tag is the version being released ─────────────────────────────
version=$(sed -n 's/^version *= *"\([^"]*\)".*/\1/p' "$cargo" | head -n 1)
[ -n "$version" ] || die "$cargo_name has no version line"
[ "$tag" = "v$version" ] || die "tag $tag is not v$version (the version in $cargo_name)"
ns="jupynvim-release-$tag"

# ── 4. a key file the installer takes ────────────────────────────────────
check_allowed "$allowed" "$allowed_name"

# ── 5. the key, in a dir of its own ──────────────────────────────────────
# A signal exits, so the EXIT trap removes the dir then too.
key_dir=
trap '[ -z "$key_dir" ] || rm -rf "$key_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
key_dir=$(mktemp -d "${TMPDIR:-/tmp}/release_sign.XXXXXX") || { key_dir=; die "cannot make a temp dir"; }
# printf is a shell builtin: the key text is in no process's arguments
( umask 077 && printf '%s\n' "$RELEASE_SIGNING_KEY" > "$key_dir/key" ) || die "cannot write the key to $key_dir"
# and in no environment of the tools run below
unset RELEASE_SIGNING_KEY
if ! ssh-keygen -y -P '' -f "$key_dir/key" > "$key_dir/key.pub" 2> "$key_dir/err" < /dev/null; then
  why=$(head -n 1 "$key_dir/err")
  die "RELEASE_SIGNING_KEY is not an OpenSSH private key without a passphrase${why:+ ($why)}"
fi
# Its line must have no option: some ssh-keygen versions (OpenSSH 8.4, for
# one) skip a line with valid-before or valid-after, so every install there
# would refuse the release. A key on no line is refused here, before
# anything is written; step 8 still verifies every signature.
pub=$(cut -d' ' -f2 "$key_dir/key.pub")
on=$(awk -v k="$pub" '
  /^[ \t]*$/ || /^[ \t]*#/ { next }
  $2 == "ssh-ed25519" && $3 == k { plain = 1 }
  $3 == "ssh-ed25519" && $4 == k { option = 1 }
  END { print (plain ? "plain" : (option ? "option" : "none")) }
' "$allowed") || die "cannot read $allowed_name"
[ "$on" != option ] || die "the line of RELEASE_SIGNING_KEY in $allowed_name has an option; the key that signs releases needs a line without one (some ssh-keygen versions skip such a line)"
[ "$on" != none ] || die "a signature by RELEASE_SIGNING_KEY does not verify against $allowed_name: RELEASE_SIGNING_KEY is not the key listed there"

# ── 6. DIR holds plain files with safe names, and nothing signed yet ─────
# ssh-keygen -Y sign keeps a .sig that is already there (it asks before
# overwriting and, with no terminal, writes nothing and exits 0), so an
# old signature could pass for a new one.
cd "$dir" || die "cannot enter $dir_name"
n=0
for f in * .[!.]* ..?*; do
  [ -e "$f" ] || [ -h "$f" ] || continue
  case "$f" in
    [A-Za-z0-9]*) ;;
    *) die "$dir_name/$f is not a safe file name (letters, digits, '.', '_' and '-', starting with a letter or digit)" ;;
  esac
  case "$f" in
    *[!A-Za-z0-9._-]*) die "$dir_name/$f is not a safe file name (letters, digits, '.', '_' and '-', starting with a letter or digit)" ;;
  esac
  { [ ! -h "$f" ] && [ -f "$f" ]; } || die "$dir_name/$f is not a plain file"
  case "$f" in
    *.sig | SHA256SUMS) die "$dir_name already has $f; sign a fresh directory" ;;
  esac
  n=$((n + 1))
done
[ "$n" -gt 0 ] || die "$dir_name has no assets"

# ── 7. SHA256SUMS over every asset ───────────────────────────────────────
# the names are expanded before the redirection creates SHA256SUMS
set -- *
sums "$@" > SHA256SUMS || die "could not sum the assets"
lines=$(wc -l < SHA256SUMS | tr -d ' ')
[ "$lines" = "$#" ] || die "SHA256SUMS has $lines lines for $# assets"

# ── 8. sign each asset and SHA256SUMS, and verify as the installer does ──
for f in "$@" SHA256SUMS; do
  ssh-keygen -q -Y sign -f "$key_dir/key" -n "$ns" "$f" < /dev/null > /dev/null 2> "$key_dir/err" \
    || die "ssh-keygen could not sign $f ($(head -n 1 "$key_dir/err"))"
  [ -s "$f.sig" ] || die "ssh-keygen wrote no signature for $f"
  good=
  if out=$(ssh-keygen -Y verify -f "$allowed" -I "$PRINCIPAL" -n "$ns" -s "$f.sig" < "$f" 2> /dev/null); then
    case "$out" in
      "Good \"$ns\" signature for $PRINCIPAL with "*) good=1 ;;
    esac
  fi
  [ -n "$good" ] || die "the signature of $f does not verify against $allowed_name (no Good line for $PRINCIPAL from ssh-keygen -Y verify)"
done

# ── 9. what was signed, and with which key ───────────────────────────────
fp=$(ssh-keygen -l -f "$key_dir/key.pub" | cut -d' ' -f2)
cat SHA256SUMS
printf 'release_sign: signed %d files for %s with %s\n' "$(($# + 1))" "$tag" "$fp"
