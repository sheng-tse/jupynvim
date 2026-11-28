#!/usr/bin/env bash
# The release workflow, checked from .github/workflows/release.yml itself
# and its signing step run for real in a python:3.6 container (Debian 11,
# OpenSSH 8.4p1) with no network:
#
#   SG-01  actionlint finds nothing; the build matrix makes exactly the
#          aarch64-apple-darwin, x86_64-unknown-linux-musl and
#          aarch64-unknown-linux-musl cores, the arm64 Linux one on an
#          ubuntu-24.04-arm runner; build and build-lib pin one ziglang
#          and one cargo-zigbuild, the same in both, and the cargo-zigbuild
#          and zig on PATH are those versions; a local cargo zigbuild of
#          aarch64-unknown-linux-musl with them gives a static arm64 ELF
#          that prints "jupynvim-core <version>" in the container
#   SG-02  the release job's sign step gets the signing key from its
#          protected environment's secret, and no other step names it; its
#          own run, with a throwaway key: exit 0, a SHA256SUMS of all eight
#          assets with the hashes this machine computes, and SHA256SUMS.sig
#          and every asset's .sig verify with ssh-keygen -Y verify against
#          the throwaway allowed_signers for jupynvim-release-v<version>; a
#          key that file does not list fails the step and writes nothing
#          (no .sig, no SHA256SUMS)
#   SG-03  the release job may write id-token and attestations, and after
#          the sign step actions/attest-build-provenance@v4 attests the
#          subjects SHA256SUMS lists (SG-02 shows it lists every binary).
#          gh attestation verify needs a published release: after the first
#          signed tag, gh attestation verify <asset> --repo sheng-tse/jupynvim
#
# Not part of tests/run_all.sh. It needs docker with a local python:3.6
# image (docker pull python:3.6), actionlint, ruby with its yaml library,
# file, ssh-keygen, shasum or sha256sum, and cargo with cargo-zigbuild and
# zig (rustup target add aarch64-unknown-linux-musl). A tool that is missing
# is a FAIL that names it, never a skip:
#
#   JNV_ACTIONLINT     the actionlint to run (default: actionlint on PATH)
#   JNV_ZIGBUILD_PATH  a dir put first on PATH for cargo-zigbuild and zig:
#                      a venv with pip install ziglang==<pin>
#                      cargo-zigbuild==<pin>, the versions release.yml pins
#
# CI builds with the current stable rustc: set RUSTUP_TOOLCHAIN (and
# RUSTUP_HOME for a rustup home of its own) to the newest stable you have,
# with the aarch64-unknown-linux-musl target; SG-01 prints the rustc it used.
#
# The cross build goes to core/target/aarch64-unknown-linux-musl, as
# :JupynvimCrossBuild's does. The container's name is this run's own
# (jnv-release-showcase-<pid>-<random>), removed when this script exits; it
# stops by itself after 600 s.
#
#   JNV_ACTIONLINT=<path> JNV_ZIGBUILD_PATH=<dir> RUSTUP_TOOLCHAIN=<stable> \
#     bash tests/container/signing/release_showcase.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WF="$ROOT/.github/workflows/release.yml"
IMAGE=python:3.6
CT="jnv-release-showcase-$$-$RANDOM"
ARM=aarch64-unknown-linux-musl
ACTIONLINT="${JNV_ACTIONLINT:-actionlint}"
if [ -n "${JNV_ZIGBUILD_PATH:-}" ]; then PATH="$JNV_ZIGBUILD_PATH:$PATH"; export PATH; fi

FAILS=0
ok() { echo "ok $1"; }
fail() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }
holds() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }
load() { sysctl -n vm.loadavg 2>/dev/null || cut -d' ' -f1-3 /proc/loadavg; }
finish() {
  echo
  if [ "$FAILS" -eq 0 ]; then echo "ALL RELEASE SHOWCASE CHECKS PASSED"; exit 0; fi
  echo "RELEASE SHOWCASE: $FAILS CHECK(S) FAILED"
  exit 1
}

WORK="$(mktemp -d "$TMPDIR/jnv_release_showcase.XXXXXX")" || { echo "FAIL release showcase: no work dir"; exit 1; }
jnv_on_exit "rm -rf '$WORK'"
echo "   load $(load)"

# ── the tools ───────────────────────────────────────────
type -P "$ACTIONLINT" >/dev/null 2>&1 \
  || fail "tool: actionlint is not at JNV_ACTIONLINT=$ACTIONLINT (set JNV_ACTIONLINT to its path)"
ruby -ryaml -e 'exit 0' >/dev/null 2>&1 || fail "tool: ruby with its yaml library is not on PATH"
type -P cargo >/dev/null 2>&1 || fail "tool: cargo is not on PATH"
type -P cargo-zigbuild >/dev/null 2>&1 \
  || fail "tool: cargo-zigbuild is not on PATH (set JNV_ZIGBUILD_PATH to a dir that has it)"
{ type -P zig >/dev/null 2>&1 || python3 -c 'import ziglang' >/dev/null 2>&1; } \
  || fail "tool: neither zig nor python3 with ziglang is on PATH (set JNV_ZIGBUILD_PATH to a dir that has them)"
type -P file >/dev/null 2>&1 || fail "tool: file is not on PATH"
type -P ssh-keygen >/dev/null 2>&1 || fail "tool: ssh-keygen is not on PATH"
{ type -P shasum >/dev/null 2>&1 || type -P sha256sum >/dev/null 2>&1; } || fail "tool: neither shasum nor sha256sum is on PATH"
{ type -P docker >/dev/null 2>&1 && docker image inspect "$IMAGE" >/dev/null 2>&1; } \
  || fail "tool: docker with a local $IMAGE image (docker pull $IMAGE)"
[ -f "$WF" ] || fail "no workflow at $WF"
[ "$FAILS" -eq 0 ] || finish

VERSION="$(sed -n 's/^version *= *"\([^"]*\)".*/\1/p' "$ROOT/core/Cargo.toml" | head -n 1)"
TAG="v$VERSION"
NS="jupynvim-release-$TAG"
sha_of() { local s; s="$(shasum -a 256 "$1" 2>/dev/null || sha256sum "$1")"; printf '%s' "${s%% *}"; }
# the eight assets a release publishes: four cores (the -gnu one is a copy
# of the x86_64 musl core) and four libraries, as the installer fetches them
ASSETS="jupynvim-core-aarch64-apple-darwin jupynvim-core-x86_64-unknown-linux-musl
jupynvim-core-x86_64-unknown-linux-gnu jupynvim-core-$ARM libjupynvim-aarch64-apple-darwin.dylib
libjupynvim-x86_64-apple-darwin.dylib libjupynvim-x86_64-unknown-linux-gnu.so
libjupynvim-aarch64-unknown-linux-gnu.so"

# ── the workflow, read with ruby's yaml ─────────────────
# check.rb SECTION prints ok and FAIL lines; sg01 also writes the pinned
# "<ziglang> <cargo-zigbuild>" to $WORK/zig-pins, sg02 the sign step's run
# to $WORK/sign-run.txt
cat > "$WORK/check.rb" <<'RUBY'
require "yaml"
wf_path, out_dir, section = ARGV
$fails = 0
def chk(name, cond, detail = nil)
  if cond then puts "ok #{name}"
  else puts "FAIL #{name}#{detail.nil? ? "" : "  -- #{detail}"}"; $fails += 1 end
end
text = File.read(wf_path)
wf = YAML.safe_load(text) || {}
jobs = wf["jobs"] || {}
rel = jobs["release"] || {}
steps = rel["steps"] || []
sign_i = steps.index { |s| s["name"] == "sign" }
sign = sign_i && steps[sign_i]
case section
when "sg01"
  build = jobs["build"] || {}
  rows = build.dig("strategy", "matrix", "include") || []
  targets = rows.map { |r| r["target"] }
  want = %w[aarch64-apple-darwin x86_64-unknown-linux-musl aarch64-unknown-linux-musl]
  chk("SG-01 the build matrix makes exactly #{want.join(", ")}", targets.sort == want.sort, targets.inspect)
  arm = rows.find { |r| r["target"] == "aarch64-unknown-linux-musl" }
  chk("SG-01 the arm64 Linux core is built on ubuntu-24.04-arm", arm && arm["os"] == "ubuntu-24.04-arm", arm.inspect)
  chk("SG-01 each row runs on its own os (runs-on: ${{ matrix.os }})", build["runs-on"] == "${{ matrix.os }}",
      build["runs-on"].inspect)
  # each pip line of a job that installs zig and cargo-zigbuild, as
  # [ziglang, cargo-zigbuild]; a shell comment line runs nothing
  pins = %w[build build-lib].map do |jn|
    ((jobs[jn] || {})["steps"] || []).flat_map do |s|
      next [] unless s["run"].is_a?(String)
      s["run"].each_line.reject { |l| l =~ /\A\s*#/ }.flat_map { |l| l.scan(/install ziglang==(\S+) cargo-zigbuild==(\S+)/) }
    end
  end
  one = pins.all? { |p| p.size == 1 } && pins[0] == pins[1]
  chk("SG-01 build and build-lib pin one ziglang and one cargo-zigbuild, the same in both", one,
      "build #{pins[0].inspect}, build-lib #{pins[1].inspect}")
  File.write(File.join(out_dir, "zig-pins"), "#{pins[0][0][0]} #{pins[0][0][1]}\n") if one
when "sg02"
  chk("SG-02 the release job has a step named sign", !sign.nil?, steps.map { |s| s["name"] || s["uses"] }.inspect)
  chk("SG-02 the sign step's env is exactly RELEASE_SIGNING_KEY: ${{ secrets.RELEASE_SIGNING_KEY }}",
      sign && sign["env"] == { "RELEASE_SIGNING_KEY" => "${{ secrets.RELEASE_SIGNING_KEY }}" }, sign && sign["env"].inspect)
  chk("SG-02 the release job runs in the protected environment release", rel["environment"] == "release",
      rel["environment"].inspect)
  others = []
  others << "the workflow's env" if (wf["env"] || {}).to_s.include?("RELEASE_SIGNING_KEY")
  jobs.each do |jn, j|
    others << "job #{jn}'s env" if (j["env"] || {}).to_s.include?("RELEASE_SIGNING_KEY")
    (j["steps"] || []).each_with_index do |s, i|
      next if jn == "release" && i == sign_i
      others << "#{jn} step #{i + 1} (#{s["name"] || s["uses"]})" if s.to_s.include?("RELEASE_SIGNING_KEY")
    end
  end
  n = text.scan("secrets.RELEASE_SIGNING_KEY").size
  chk("SG-02 no other step, job or workflow env names the secret (it appears once in the file)",
      others.empty? && n == 1, "#{others.join(", ")}; #{n} times")
  plain = sign && sign["shell"].nil? && sign["working-directory"].nil? && rel["defaults"].nil? && wf["defaults"].nil?
  chk("SG-02 the sign step runs on #{rel["runs-on"]} in the workspace under the default shell (bash -eo pipefail)",
      plain && rel["runs-on"] == "ubuntu-latest", sign.inspect)
  if sign && sign["run"].is_a?(String) then File.write(File.join(out_dir, "sign-run.txt"), sign["run"]) end
when "sg03"
  perms = rel["permissions"] || {}
  chk("SG-03 the release job may write id-token and attestations",
      perms["id-token"] == "write" && perms["attestations"] == "write", perms.inspect)
  att_i = steps.index { |s| s["uses"] == "actions/attest-build-provenance@v4" }
  chk("SG-03 a step after sign uses actions/attest-build-provenance@v4", !att_i.nil? && !sign_i.nil? && att_i > sign_i,
      "attest at #{att_i.inspect}, sign at #{sign_i.inspect}")
  chk("SG-03 it attests what SHA256SUMS lists: subject-checksums: artifacts/SHA256SUMS",
      att_i && steps[att_i]["with"] == { "subject-checksums" => "artifacts/SHA256SUMS" }, att_i && steps[att_i].inspect)
end
exit($fails > 0 ? 1 : 0)
RUBY
# ruby_checks SECTION: its lines, every FAIL counted
ruby_checks() {
  local out n
  out="$(ruby "$WORK/check.rb" "$WF" "$WORK" "$1" 2>&1)"
  printf '%s\n' "$out"
  n="$(printf '%s\n' "$out" | grep -c '^FAIL')"
  FAILS=$((FAILS + n))
  if ! printf '%s\n' "$out" | grep -q '^ok \|^FAIL '; then fail "ruby could not read $WF"; fi
}

# ── SG-01 ───────────────────────────────────────────────
echo "-- SG-01 the build matrix, and a local arm64 Linux build"
LINT="$(cd "$ROOT" && "$ACTIONLINT" -no-color .github/workflows/release.yml 2>&1)"
LINT_RC=$?
[ -z "$LINT" ] || printf '%s\n' "$LINT" | head -n 20 | sed 's/^/   /'
holds "SG-01 actionlint on release.yml exits 0 and prints nothing (exit $LINT_RC)" '[ "$LINT_RC" = 0 ] && [ -z "$LINT" ]'
ruby_checks sg01
# the cargo-zigbuild and zig this build uses are the ones release.yml pins,
# and the rustc is named: CI builds with the current stable
PIN_ZIG="" PIN_CZB=""
[ -f "$WORK/zig-pins" ] && read -r PIN_ZIG PIN_CZB < "$WORK/zig-pins"
ZB="$(cargo-zigbuild --version 2>&1 | head -n 1)"
ZV="$(python3 -c 'import importlib.metadata as m; print(m.version("ziglang"))' 2>/dev/null || zig version 2>/dev/null)"
RV="$(rustc --version 2>&1 | head -n 1)"
echo "   $ZB; ziglang $ZV; $RV"
holds "SG-01 cargo-zigbuild on PATH is the pinned ${PIN_CZB:-?} ($ZB)" '[ -n "$PIN_CZB" ] && [ "$ZB" = "cargo-zigbuild $PIN_CZB" ]'
holds "SG-01 zig is the pinned ziglang ${PIN_ZIG:-?} ($ZV)" '[ -n "$PIN_ZIG" ] && [ "$ZV" = "$PIN_ZIG" ]'
# a C compiler or SDK from the caller's environment (a conda one) is not
# the one zig provides
t0=$(date +%s)
( cd "$ROOT/core" && perl -e 'alarm 3600; exec @ARGV' env -u CC -u CXX -u LD -u LDFLAGS -u CFLAGS -u CPPFLAGS \
    -u SDKROOT -u CONDA_BUILD_SYSROOT cargo zigbuild --release --target "$ARM" -p jupynvim-core ) > "$WORK/zigbuild.log" 2>&1
ZRC=$?
holds "SG-01 cargo zigbuild --release --target $ARM -p jupynvim-core with $RV exits 0 ($(( $(date +%s) - t0 )) s, load $(load))" \
  '[ "$ZRC" = 0 ]'
[ "$ZRC" = 0 ] || tail -n 15 "$WORK/zigbuild.log" | sed 's/^/   /'
BIN="$ROOT/core/target/$ARM/release/jupynvim-core"
DESC="$(file -b "$BIN" 2>&1)"
echo "   file: $DESC"
holds "SG-01 file says the build is a static 64-bit arm64 ELF" \
  'case "$DESC" in *"ELF 64-bit"*aarch64*) true ;; *) false ;; esac && case "$DESC" in *"statically linked"*|*"static-pie linked"*) true ;; *) false ;; esac'

# ── the container ───────────────────────────────────────
mkdir -p "$WORK/w" "$WORK/arm"
cp "$BIN" "$WORK/arm/jupynvim-core" 2>/dev/null
# removed on exit only once it is this run's: a name taken already is
# another's. Files the container writes as root in /w are handed back first.
if docker run -d --rm --network none --platform linux/arm64 --name "$CT" -v "$WORK/w:/w" -v "$WORK/arm:/b:ro" \
    "$IMAGE" sleep 600 >/dev/null; then
  jnv_on_exit "docker rm -f '$CT' >/dev/null 2>&1"
  jnv_on_exit "docker exec '$CT' chown -R $(id -u):$(id -g) /w >/dev/null 2>&1"
else
  fail "docker could not start $CT"
  finish
fi
echo "   container: $(docker exec "$CT" /bin/sh -c 'printf "%s, %s" "$(uname -m)" "$(ssh -V 2>&1)"')"
RUNV="$(docker exec "$CT" /b/jupynvim-core --version 2>&1)"
echo "   in $IMAGE: $RUNV"
holds "SG-01 the arm64 build prints jupynvim-core $VERSION in $IMAGE (linux/arm64, no network)" \
  '[ "$RUNV" = "jupynvim-core $VERSION" ]'

# ── SG-02 ───────────────────────────────────────────────
echo "-- SG-02 the sign step, run with a throwaway key"
ruby_checks sg02
RUN="$(cat "$WORK/sign-run.txt" 2>/dev/null)"
echo "   run: $RUN"
keygen() { env -u SSH_AUTH_SOCK ssh-keygen "$@"; }
keygen -q -t ed25519 -N '' -C jnv-test -f "$WORK/release" && keygen -q -t ed25519 -N '' -C jnv-test -f "$WORK/other" \
  || { fail "ssh-keygen could not make a key"; finish; }
# mktree NAME: the files the sign step reads, as the checkout and the
# download step leave them, the arm64 Linux core the one built above
mktree() {
  local d="$WORK/w/$1" n
  mkdir -p "$d/.github/scripts" "$d/core" "$d/keys" "$d/artifacts"
  cp "$ROOT/.github/scripts/release_sign.sh" "$d/.github/scripts/" 2>/dev/null
  cp "$ROOT/core/Cargo.toml" "$d/core/"
  { grep '^#' "$ROOT/keys/allowed_signers" 2>/dev/null
    printf 'jupynvim-release %s jnv-test\n' "$(cut -d' ' -f1,2 "$WORK/release.pub")"; } > "$d/keys/allowed_signers"
  for n in $ASSETS; do
    if [ "$n" = "jupynvim-core-$ARM" ]; then cp "$BIN" "$d/artifacts/$n"
    else head -c 1024 /dev/urandom > "$d/artifacts/$n"; fi
  done
}
# sign NAME KEY: the step's run in /w/NAME as the job runs it, the key with
# the newline a key file ends with
sign() {
  RELEASE_SIGNING_KEY="$(cat "$WORK/$2")"$'\n' docker exec -e RELEASE_SIGNING_KEY -e GITHUB_REF_NAME="$TAG" \
    -w "/w/$1" "$CT" bash --noprofile --norc -eo pipefail -c "$RUN" > "$WORK/sign-$1.out" 2>&1
}
verify() { keygen -Y verify -f "$2" -I jupynvim-release -n "$NS" -s "$1.sig" 2>&1 < "$1"; }

mktree good
sign good release
SRC=$?
tail -n 2 "$WORK/sign-good.out" | sed 's/^/   /'
holds "SG-02 the sign step has a run, and it exits 0 (exit $SRC)" '[ -n "$RUN" ] && [ "$SRC" = 0 ]'
[ "$SRC" = 0 ] || tail -n 10 "$WORK/sign-good.out" | sed 's/^/   /'
A="$WORK/w/good/artifacts"
WANT="$(for n in $ASSETS; do printf '%s  %s\n' "$(sha_of "$A/$n")" "$n"; done | LC_ALL=C sort)"
GOT="$(LC_ALL=C sort "$A/SHA256SUMS" 2>/dev/null)"
holds "SG-02 SHA256SUMS has exactly 8 lines, each the hash this machine computes and the asset's name" \
  '[ "$(wc -l 2>/dev/null < "$A/SHA256SUMS" | tr -d " ")" = 8 ] && [ "$GOT" = "$WANT" ]'
SUMS_SAID="$(verify "$A/SHA256SUMS" "$WORK/w/good/keys/allowed_signers")"
echo "   SHA256SUMS: $SUMS_SAID"
holds "SG-02 SHA256SUMS.sig verifies with ssh-keygen -Y verify for jupynvim-release in $NS" \
  'case "$SUMS_SAID" in "Good \"$NS\" signature for jupynvim-release with "*) true ;; *) false ;; esac'
good=0
for n in $ASSETS; do
  case "$(verify "$A/$n" "$WORK/w/good/keys/allowed_signers")" in
    "Good \"$NS\" signature for jupynvim-release with "*) good=$((good + 1)) ;;
  esac
done
holds "SG-02 every asset's .sig verifies the same way ($good of 8)" '[ "$good" = 8 ]'

mktree other
sign other other
ORC=$?
tail -n 1 "$WORK/sign-other.out" | sed 's/^/   /'
holds "SG-02 a key the allowed signers do not list fails the step (exit $ORC)" '[ "$ORC" != 0 ]'
holds "SG-02 and it says the key is not the one listed there" \
  'grep -q "RELEASE_SIGNING_KEY is not the key listed there" "$WORK/sign-other.out"'
SIGS="$(cd "$WORK/w/other/artifacts" && ls -A | grep '\.sig$' | tr '\n' ' ')"
holds "SG-02 and no .sig is written (${SIGS:-none})" '[ -z "$SIGS" ]'
holds "SG-02 and no SHA256SUMS is written" '[ ! -e "$WORK/w/other/artifacts/SHA256SUMS" ]'

# ── SG-03 ───────────────────────────────────────────────
echo "-- SG-03 build provenance"
ruby_checks sg03
holds "SG-03 actionlint on release.yml exits 0 and prints nothing (the run above)" '[ "$LINT_RC" = 0 ] && [ -z "$LINT" ]'
echo "   gh attestation verify needs a published release: gh attestation verify <asset> --repo sheng-tse/jupynvim"

finish
