#!/usr/bin/env bash
# Tests the ISO's update wiring: the chroot hook that gives an installed system its Mori
# apt source, and the checks iso/build.sh makes before it starts a build.
#
# A live image cannot be built here to check this - it needs live-build, a network and an
# hour of CPU - so both halves are driven against fixture trees and a stubbed live-build.
# What is not simulated is the thing that matters: the files the hook reads and writes are
# the ones live-build puts in the chroot (config/archives renders mori.list;
# mori-archive-keyring installs the keyring and /etc/mori-update/config.json; the package
# list names the two packages), and the assertions are about the source the installed
# system ends up with. Whether the image boots and installs from it is a separate, later
# claim, and this script does not make it.
#
# The stubbed mori-update prints a chosen status. The real updater's own behaviour against
# a real tree is covered by debian/ci/test-mori-update.sh, by install-check.sh on a system
# that installed the archive, and by nothing here - which is why the hook's final
# no-archive check is exercised with a stub that says no-archive.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
hook="$tree/iso/config/hooks/normal/0140-mori-archive.hook.chroot"
build="$tree/iso/build.sh"

passed=0
failed=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-iso-lab.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }
# grep -q closes the pipe on its writer, which under pipefail reports the writer's status
# rather than the match. Capture the text, match from that.
says() { grep -Eq -- "$1" <<<"$2"; }

# A fixture tree as the hook finds it inside a chroot. $status is what the stub updater
# prints for its last check, so the caller can say "this image reports no archive".
#
# The conffile beside mori.list is what mori-archive-keyring installs: the package owns the
# archive URI now, so the hook compares against it instead of writing one.
fixture() { # fixture <name> [status]
  local root="$scratch/$1" status="${2:-status:      available}"
  mkdir -p "$root/etc/apt/sources.list.d" "$root/etc/apt/trusted.gpg.d" \
           "$root/etc/mori-update" "$root/usr/share/keyrings" "$root/usr/sbin"
  cat > "$root/etc/apt/sources.list.d/mori.list" <<'EOF'
# Mori OS's own archive, rendered by iso/build.sh from MORI_APT_LINE.
deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main
EOF
  cat > "$root/etc/apt/sources.list.d/mori-os.sources" <<'EOF'
# Comments, as the shipped file has them, because the hook compares parsed fields.
Types: deb
URIs: https://downloads.example/debian
Suites: trixie-nightly
Components: main
Architectures: amd64
Signed-By: /usr/share/keyrings/mori-os-archive-keyring.gpg
EOF
  cat > "$root/etc/apt/sources.list.d/debian.sources" <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie
Components: main
EOF
  printf 'fake keyring\n' > "$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
  cat > "$root/etc/mori-update/config.json" <<'EOF'
{
 "architecture": "amd64",
 "component": "main",
 "suite": "trixie-nightly"
}
EOF
  cat > "$root/usr/sbin/mori-update" <<EOF
#!/bin/sh
printf '%s\n' '$status'
printf '%s\n' 'archive:     https://downloads.example/debian'
EOF
  chmod 755 "$root/usr/sbin/mori-update"
  printf '%s\n' "$root"
}

# run_hook <root> [line] : the hook against that tree, optionally replacing the deb line.
run_hook() {
  local root=$1 line=${2:-}
  if [[ -n $line ]]; then
    grep -v '^deb ' "$root/etc/apt/sources.list.d/mori.list" > "$scratch/base"
    { cat "$scratch/base"; printf '%s\n' "$line"; } \
      > "$root/etc/apt/sources.list.d/mori.list"
  fi
  MORI_ROOT="$root" sh "$hook" 2>&1
}

expect_hook_fail() { # expect_hook_fail <label> <pattern> <root> [line]
  local label=$1 pattern=$2 root=$3 line="${4:-}" out status=0
  out="$(run_hook "$root" "$line")" || status=$?
  if (( status == 0 )); then
    bad "$label: the hook accepted it and wrote $(head -c 120 <<<"$out" | tr '\n' ' ')"
  elif grep -Eqi -- "$pattern" <<<"$out"; then
    ok "$label"
  else
    bad "$label: it refused, but said $(head -c 200 <<<"$out" | tr '\n' ' ')"
  fi
}

[[ -x $hook ]] || { echo "the hook is missing or not executable: $hook" >&2; exit 1; }
[[ -f $build ]] || { echo "no iso/build.sh at $build" >&2; exit 1; }
sh -n "$hook" || { echo "the hook does not parse as /bin/sh" >&2; exit 1; }
[[ -x $(command -v sh) ]] || { echo "no /bin/sh" >&2; exit 1; }

say "== step 1: the source an installed system ends up with =="
root="$(fixture good)"
sources="$root/etc/apt/sources.list.d/mori-os.sources"
before="$(sha256sum "$sources" | cut -d' ' -f1)"
if out="$(run_hook "$root")"; then
  ok "the hook ran on a chroot that has the keyring, the updater and the package's source"
else
  bad "the hook refused a correct tree: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
# The file belongs to mori-archive-keyring: dpkg records it in conffiles and an image build
# that rewrote it would leave every installed system with a modified conffile and a source
# that the next keyring upgrade argues with. So the hook may read it and nothing else.
after="$(sha256sum "$sources" 2>/dev/null | cut -d' ' -f1)"
if [[ $before == "$after" && -n $after ]]; then
  ok "the package's mori-os.sources is left exactly as mori-archive-keyring installed it"
else
  bad "the hook changed the conffile it is supposed to verify: ${before:-absent} -> ${after:-absent}"
fi
for field in "Types: deb" "URIs: https://downloads.example/debian" \
             "Suites: trixie-nightly" "Components: main" "Architectures: amd64" \
             "Signed-By: /usr/share/keyrings/mori-os-archive-keyring.gpg"; do
  if grep -qxF "$field" "$sources"; then
    ok "the installed source carries $field"
  else
    bad "the installed source does not carry [$field]"
  fi
done
# The one-line build entry and the global-trust copy must not survive into the image:
# leaving them would mean the system has a second, differently authenticated route to
# the same archive, which is the thing the keyring exists to replace.
[[ -e $root/etc/apt/sources.list.d/mori.list ]] \
  && bad "the build's one-line source survived into the image" \
  || ok "the build's one-line source is gone"
root2="$(fixture trustedleft)"
printf 'key\n' > "$root2/etc/apt/trusted.gpg.d/mori.gpg"
run_hook "$root2" >/dev/null || true
[[ -e "$root2/etc/apt/trusted.gpg.d/mori.gpg" ]] \
  && bad "the archive key stayed in /etc/apt/trusted.gpg.d, where it authenticates every source" \
  || ok "the key is not left in the global trust store"
if says 'agrees with the build line' "${out:-}"; then
  ok "the hook says what it checked rather than what it wrote"
else
  bad "the hook's report is not about verification: $(head -c 160 <<<"${out:-}")"
fi

# A build tree carries Debian's own source as well, and the guard below must not treat it as
# foreign: refusing it would fail every real image.
if [[ -e "$root/etc/apt/sources.list.d/debian.sources" ]]; then
  ok "Debian's own source beside Mori's is left where apt put it"
else
  bad "the hook removed Debian's own source file"
fi

# More than one component, on both sides: the comparison has to be against the shipped file,
# not against a value this test happens to expect, or a Mori archive that grows a second
# component would be refused by the very check meant to allow it.
root3="$(fixture multicomp)"
sed -i 's/^Components: main$/Components: main contrib non-free/' "$root3/etc/apt/sources.list.d/mori-os.sources"
if run_hook "$root3" 'deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main contrib non-free' >/dev/null; then
  ok "a build line and a shipped source that agree on every component are accepted"
else
  bad "matching multi-component stanzas were refused: $(run_hook "$root3" 'deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main contrib non-free' 2>&1 | head -c 160)"
fi

# iso/build.sh renders the build entry from whatever MORI_APT_LINE said, and debian/archive.sh
# emits the short arch= spelling. Refusing it would fail a correct image, so it is accepted
# here against the same shipped conffile, not against a second expectation.
root4="$(fixture shortarch)"
if run_hook "$root4" 'deb [arch=amd64] https://downloads.example/debian trixie-nightly main' >/dev/null; then
  ok "the short arch=amd64 spelling iso/build.sh renders is accepted"
else
  bad "arch=amd64 was refused: $(run_hook "$root4" 'deb [arch=amd64] https://downloads.example/debian trixie-nightly main' 2>&1 | head -c 160)"
fi

say "== step 2: what the hook refuses =="
# Each of these is a state a build could plausibly end up in. The point is not that the
# hook exits non-zero - it is that it says the reason, because the person reading a red
# ISO job has only this line.
r="$(fixture foreignsource)"
printf 'deb https://download.cutefish.org/debian trixie-nightly main\n' \
  > "$r/etc/apt/sources.list.d/cutefish.list"
expect_hook_fail "another project's source shipped in the image is refused" "neither Debian" "$r"
# The key is the worse half of the same mistake: a file in trusted.gpg.d authenticates every
# source on the machine, so an image carrying it is not the signed-archive system the hook
# just confirmed the sources describe.
r="$(fixture foreignkey)"
printf 'not debian\n' > "$r/etc/apt/trusted.gpg.d/cutefish.key.asc"
expect_hook_fail "a non-Debian key left in the global trust store is refused" "trusted.gpg.d" "$r"
# Mori's own build key is the opposite case: iso/build.sh puts it there on purpose so the
# bootstrap can read a signed-by= archive before the keyring package exists, and live-build - not
# this hook - takes it back out when the chroot stage is deconfigured. Deleting it here breaks that
# cleanup; measured, a build died on "rm: cannot remove
# 'chroot/etc/apt/trusted.gpg.d/mori.key.chroot.asc': No such file or directory". So the hook
# leaves it, says whose it is, and iso/build.sh refuses the tree if it survives.
r="$(fixture buildkey)"
printf 'mori build key\n' > "$r/etc/apt/trusted.gpg.d/mori.key.chroot.asc"
printf 'debian\n' > "$r/etc/apt/trusted.gpg.d/debian-archive-trixie-automatic.asc"
if out="$(run_hook "$r")"; then
  if [[ -e "$r/etc/apt/trusted.gpg.d/mori.key.chroot.asc" ]]; then
    ok "Mori's build key is left for live-build to remove rather than deleted under it"
  else
    bad "the hook deleted live-build's own file, which makes its cleanup fail"
  fi
  if [[ -e "$r/etc/apt/trusted.gpg.d/debian-archive-trixie-automatic.asc" ]]; then
    ok "Debian's own key is left alone beside it"
  else
    bad "the hook deleted Debian's key"
  fi
  if grep -q "build-time key for this archive" <<<"$out"; then
    ok "the hook names the build key instead of going quiet about it"
  else
    bad "the build key was not reported: $(head -c 160 <<<"$out" | tr '\n' ' ')"
  fi
else
  bad "a chroot carrying Mori's own build key was refused: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
# A key this build did not install is still refused beside a legitimate one.
r="$(fixture buildkeyforeign)"
printf 'mori build key\n' > "$r/etc/apt/trusted.gpg.d/mori.key.chroot.asc"
printf 'not debian\n' > "$r/etc/apt/trusted.gpg.d/third-party.key.asc"
expect_hook_fail "a third-party key is still refused beside Mori's build key" "trusted.gpg.d" "$r"
r="$(fixture nolist)"; rm -f "$r/etc/apt/sources.list.d/mori.list"
expect_hook_fail "no build source at all is refused" "no .*mori.list" "$r"
r="$(fixture twolines)"
printf 'deb https://elsewhere.example/debian trixie-nightly main\n' >> "$r/etc/apt/sources.list.d/mori.list"
if out="$(MORI_ROOT="$r" sh "$hook" 2>&1)"; then
  bad "two deb lines were accepted"
else
  grep -Eqi "one deb line" <<<"$out" && ok "two deb lines are refused" \
    || bad "two deb lines: it refused but said $(head -c 160 <<<"$out" | tr '\n' ' ')"
fi
expect_hook_fail "trusted=yes is refused" "trusted" "$(fixture trusted)" \
  'deb [trusted=yes] https://downloads.example/debian trixie-nightly main'
expect_hook_fail "an unrecognized option is refused rather than dropped" "unhandled option" \
  "$(fixture unknownopt)" \
  'deb [check-valid-until=no] https://downloads.example/debian trixie-nightly main'
expect_hook_fail "an arm64-restricted line is refused" "amd64" "$(fixture arm64)" \
  'deb [architectures=arm64 signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main'
expect_hook_fail "the short spelling of an arm64-restricted line is refused too" "amd64" \
  "$(fixture shortarm64)" 'deb [arch=arm64] https://downloads.example/debian trixie-nightly main'
expect_hook_fail "a line without the main component is refused" "component" "$(fixture nomain)" \
  'deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly contrib'
# The reason is pinned to "no suite" rather than either: with the parsing this line exercises,
# a hook that took the URI as the suite would die further on with "no main component" and an
# alternation here would have let that pass.
expect_hook_fail "a line with no suite is refused for naming no suite" "deb line names no suite" \
  "$(fixture nosuite)" \
  'deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian'
expect_hook_fail "a bare deb with only a URI is refused for naming no suite" "deb line names no suite" \
  "$(fixture bareuri)" 'deb https://downloads.example/debian'
r="$(fixture suitesplit)"
sed -i 's/"suite": "trixie-nightly"/"suite": "trixie-stable"/' "$r/etc/mori-update/config.json"
expect_hook_fail "a suite the updater is not configured for is refused" "no-archive|configured for" "$r"
r="$(fixture nokeyring)"; rm -f "$r/usr/share/keyrings/mori-os-archive-keyring.gpg"
expect_hook_fail "a chroot with no keyring is refused" "mori-archive-keyring" "$r"
r="$(fixture noupdater)"; rm -f "$r/usr/sbin/mori-update"
expect_hook_fail "a chroot with no updater is refused" "mori-update" "$r"
r="$(fixture noconfig)"; rm -f "$r/etc/mori-update/config.json"
expect_hook_fail "a chroot whose updater has no configuration is refused" "config.json" "$r"
r="$(fixture armconfig)"
sed -i 's/"architecture": "amd64"/"architecture": "arm64"/' "$r/etc/mori-update/config.json"
expect_hook_fail "an updater configured for arm64 is refused" "arm64" "$r"
expect_hook_fail "an updater that reports no-archive is refused" "no-archive" \
  "$(fixture noarchystatus 'status:      no-archive')" \
  'deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main'
# and the same fixture with a status the hook may accept, to show the refusal above was
# about the status and not about the tree.
r="$(fixture statusok)"
if run_hook "$r" >/dev/null; then
  ok "the hook accepts an updater that reports an archive"
else
  bad "the hook refused a healthy tree"
fi

say "== step 2b: the package's source against the build line =="
# These are the states where an image installs its packages from one archive and is
# configured to update from another. Nothing about them is visible on the built ISO; the
# first symptom is a machine that cannot update, weeks later.
r="$(fixture nosource)"; rm -f "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "an image whose keyring ships no source is refused" "not in the image" "$r"
r="$(fixture uri)"; sed -i 's|^URIs: .*|URIs: https://elsewhere.example/debian|' "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "a shipped source naming a different host is refused" "have to be the same place" "$r"
r="$(fixture suite)"; sed -i 's|^Suites: .*|Suites: trixie-stable|' "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "a shipped source naming a different suite is refused" "have to be the same place" "$r"
r="$(fixture component)"
expect_hook_fail "a build line offering more than the shipped source does is refused" "have to be the same place" "$r" \
  'deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main contrib'
r="$(fixture arch)"; sed -i 's|^Architectures: .*|Architectures: arm64|' "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "a shipped source pinned to arm64 is refused" "amd64 only" "$r"
r="$(fixture signedby)"; sed -i 's|^Signed-By: .*|Signed-By: /etc/apt/trusted.gpg.d/mori.gpg|' "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "a shipped source signing with a key outside the keyring is refused" "not with the keyring" "$r"
r="$(fixture trusted)"; sed -i 's|^Components: main|Components: main\nTrusted: yes|' "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "a shipped source carrying Trusted is refused" "trusted" "$r"
r="$(fixture types)"; sed -i 's|^Types: deb|Types: deb-src|' "$r/etc/apt/sources.list.d/mori-os.sources"
expect_hook_fail "a shipped source that is not a deb stanza is refused" "Types: deb" "$r"
# and the untouched fixture again, so a refusal above cannot be passing because the fixture
# stopped working for an unrelated reason.
r="$(fixture restored)"
if run_hook "$r" >/dev/null; then
  ok "the unmodified shipped source is accepted again"
else
  bad "the correct fixture no longer passes: $(run_hook "$r" 2>&1 | head -c 160)"
fi

say "== step 3: iso/build.sh before it starts a build =="
# The real build is stubbed: lb records what it was asked for and produces the file the
# script looks for afterwards. The checks under test are the ones that run before that.
stub="$scratch/bin"; mkdir -p "$stub"
cat > "$stub/lb" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "lb $*" >> "$LB_LOG"
if [[ "${1:-}" == build ]]; then
  # A real chroot exists by the time the build finishes; LB_SEED lets a test say what is in it.
  if [[ -n "${LB_SEED:-}" && -d $LB_SEED ]]; then
    mkdir -p chroot/etc/apt
    cp -a "$LB_SEED/." chroot/etc/apt/
  fi
  arch="$(dpkg --print-architecture)"
  printf 'iso\n' > "live-image-$arch.hybrid.iso"
fi
EOF
cat > "$stub/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "curl $*" >> "$LB_LOG"
for (( i = 1; i <= $#; i++ )); do
  if [[ "${!i}" == -o ]]; then
    target="${@:(i+1):1}"
    printf 'armoured key\n' > "$target"
    printf '%s\n' "$target" >> "$LB_KEY_WRITES"
    exit 0
  fi
done
exit 0
EOF
chmod +x "$stub/lb" "$stub/curl"
archive_key_path="config/archives/mori.key.chroot"

iso_copy="$scratch/iso"
cp -a "$tree/iso" "$iso_copy"
run_build() { # run_build <name> [extra assignments...]
  local name=$1; shift
  ( cd "$iso_copy" && env PATH="$stub:$PATH" LB_LOG="$scratch/$name.log" \
      LB_KEY_WRITES="$scratch/$name.keys" \
      MORI_APT_LINE="${MORI_APT_LINE:-}" MORI_APT_KEY="${MORI_APT_KEY:-}" \
      "${@}" bash "$iso_copy/build.sh" "image-$name" 2>&1 )
}

out="$(cd "$iso_copy" && env -u MORI_APT_LINE -u MORI_APT_KEY PATH="$stub:$PATH" \
        LB_LOG="$scratch/unset.log" bash build.sh image 2>&1)" || true
grep -Eqi "MORI_APT_LINE is not set" <<<"$out" \
  && ok "a build with no archive line stops here" \
  || bad "no archive line: it said $(head -c 160 <<<"$out" | tr '\n' ' ')"

# The hostname is the upstream one on purpose: this is the line iso/build.sh must refuse, and
# it cannot be tested without naming it. identity-scan.sh Rule 1 bans upstream archive
# endpoints anywhere a build reads, and honours this marker only on the line carrying it.
export MORI_APT_LINE="deb https://download.cutefish.org/debian trixie-nightly main"  # identity-scan:ignore - the line build.sh is asserted to reject
out="$(run_build upstream)" || true
grep -Eqi "does not operate" <<<"$out" \
  && ok "another project's archive is refused" \
  || bad "the upstream archive was not refused: $(head -c 160 <<<"$out" | tr '\n' ' ')"

MORI_APT_LINE="deb [trusted=yes] https://downloads.example/debian trixie-nightly main"
out="$(run_build trusted)" || true
grep -Eqi "trusted" <<<"$out" \
  && ok "a trusted line is refused before the build" \
  || bad "trusted=yes reached the build: $(head -c 160 <<<"$out" | tr '\n' ' ')"

MORI_APT_LINE="deb https://downloads.example/debian trixie-nightly main"
out="$(run_build nokey)" || true
grep -Eqi "signed-by|MORI_APT_KEY" <<<"$out" \
  && ok "an unauthenticated line with no key is refused" \
  || bad "an unauthenticated line passed: $(head -c 200 <<<"$out" | tr '\n' ' ')"

MORI_APT_LINE="deb https://downloads.example/debian trixie-nightly main"
MORI_APT_KEY="https://downloads.example/mori.asc"
out="$(run_build bykey)" || true
if grep -Eqi "key from: https://downloads.example/mori.asc" <<<"$out" \
   && [[ -f "$scratch/bykey.log" ]]; then
  ok "a key given to the build is accepted and placed where live-build reads it"
else
  bad "the key path did not run: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
# build.sh's trap removes the rendered files when it exits, so the key file is not there to
# stat afterwards. What proves the key path ran is the transfer build.sh asked for and the
# stub's record of writing it: a curl that was never called, or called without -o, would have
# left live-build with a list and no key.
if grep -qF -- "curl -fsSL https://downloads.example/mori.asc -o $archive_key_path" "$scratch/bykey.log" \
   && [[ "$(cat "$scratch/bykey.keys" 2>/dev/null)" == "$archive_key_path" ]]; then
  ok "the key is fetched to the path live-build reads from config/archives"
else
  bad "the key fetch is not in the build log: $(tr '\n' ' ' <"$scratch/bykey.log")"
fi

# The other key route is an operator who already has the armoured key on disk. build.sh
# copies it instead of fetching it, and a build that quietly fetched a URL built from a
# local path would be reaching for something nobody named.
MORI_APT_KEY="$scratch/mori.asc"
printf 'armoured public key\n' > "$MORI_APT_KEY"
out="$(run_build localkey)" || true
if grep -q "key from: $scratch/mori.asc" <<<"$out" && [[ ! -s "$scratch/localkey.keys" ]]; then
  ok "a key supplied as a local file is copied, not fetched over the network"
else
  bad "local key: $(head -c 200 <<<"$out" | tr '\n' ' ') / fetched to: $(cat "$scratch/localkey.keys" 2>/dev/null || true)"
fi
MORI_APT_KEY=""

MORI_APT_LINE="deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main"
out="$(run_build signedline)" || true
if grep -q "using: deb \[signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg\]" <<<"$out" \
   && grep -q "mori-archive-keyring and mori-update are in the package lists" <<<"$out"; then
  ok "a line that names the keyring gets through to the build"
else
  bad "the signed-by line did not pass: $(head -c 220 <<<"$out" | tr '\n' ' ')"
fi
if grep -q "^lb build$" "$scratch/signedline.log"; then
  ok "the build reached lb build with the rendered configuration"
else
  bad "lb build was never asked to run: $(tr '\n' ' ' <"$scratch/signedline.log")"
fi
if grep -q "^lb config" "$scratch/signedline.log" \
   && grep -q -- "--architecture amd64" "$scratch/signedline.log"; then
  ok "the image is configured for amd64"
else
  bad "the architecture live-build was given is not amd64"
fi
# The trap in build.sh removes the rendered files at exit, so what is checked here is that
# it did: a rendered archive file left in the tree would be committed by accident and
# would name whatever URL the person building had used.
[[ -f "$iso_copy/config/archives/mori.list.chroot" ]] \
  && bad "the rendered archive file was left in the tree" \
  || ok "the rendered build-time files are cleaned up afterwards"

# A package list that lost a package must be caught here rather than by an image that
# cannot update itself.
sed -i '/^mori-update$/d' "$iso_copy/config/package-lists/update.list.chroot"
MORI_APT_LINE="deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main"
out="$(run_build missingpkg)" || true
grep -Eqi "does not list mori-update" <<<"$out" \
  && ok "a package list without the updater stops the build" \
  || bad "the build ran with an updater missing from the lists: $(head -c 160 <<<"$out" | tr '\n' ' ')"
cp "$tree/iso/config/package-lists/update.list.chroot" "$iso_copy/config/package-lists/update.list.chroot"

# The other way the render goes wrong is a template that lost its marker: the file
# live-build reads would then carry no archive at all, and the image would be built from
# Debian alone while the log said "using: <the line that was never written>".
printf '# Mori archive, rendered by iso/build.sh\n' > "$iso_copy/config/archives/mori.list.chroot.in"
out="$(run_build nomarker)" || true
grep -Eqi "deb lines after rendering; expected 1" <<<"$out" \
  && ok "a template with no @APT_LINE@ stops the build" \
  || bad "a template with no marker got through: $(head -c 200 <<<"$out" | tr '\n' ' ')"
cp "$tree/iso/config/archives/mori.list.chroot.in" "$iso_copy/config/archives/mori.list.chroot.in"
out="$(run_build restyled)" || true
grep -q "^lb build$" "$scratch/restyled.log" \
  && ok "the template was restored and the build runs again" \
  || bad "the restored template no longer builds: $(head -c 200 <<<"$out" | tr '\n' ' ')"

say "== step 3b: what the finished tree the image was made from may carry =="
# The chroot tree is what gets squashfs'd, so build.sh looks at it after live-build has finished.
# This is the half the chroot hook cannot do: it runs before live-build deconfigures the archives
# entry it installed, so a file that survives the deconfiguration is invisible to it.
MORI_APT_LINE="deb [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] https://downloads.example/debian trixie-nightly main"
MORI_APT_KEY=""
seed="$scratch/seed"; mkdir -p "$seed/trusted.gpg.d" "$seed/sources.list.d"
printf 'debian\n' > "$seed/trusted.gpg.d/debian-archive-trixie-automatic.asc"
printf 'Types: deb\nURIs: http://deb.debian.org/debian\nSuites: trixie\nComponents: main\n' > "$seed/sources.list.d/debian.sources"
printf 'Signed-By: /usr/share/keyrings/mori-os-archive-keyring.gpg\n' > "$seed/sources.list.d/mori-os.sources"
rm -rf "$iso_copy/chroot"
out="$(run_build cleanimage LB_SEED="$seed")" || true
if grep -q "Debian.s apt files and Mori.s keyring conffile" <<<"$out"; then
  ok "a finished tree carrying Debian's keys and Mori's conffile is accepted"
else
  bad "the clean tree was refused: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
printf 'not debian\n' > "$seed/trusted.gpg.d/cutefish.key.asc"
rm -rf "$iso_copy/chroot"
out="$(run_build foreignkeyimage LB_SEED="$seed")" || true
if grep -q "^lb build$" "$scratch/foreignkeyimage.log" \
   && grep -Eqi "neither Debian's nor Mori's" <<<"$out" \
   && [[ ! -f "$iso_copy/image-foreignkeyimage.iso" ]]; then
  ok "a third-party key in the finished tree stops the image"
else
  bad "a foreign key in the finished tree got through: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
rm -f "$seed/trusted.gpg.d/cutefish.key.asc"
printf 'mori build key\n' > "$seed/trusted.gpg.d/mori.key.chroot.asc"
rm -rf "$iso_copy/chroot"
out="$(run_build buildkeyimage LB_SEED="$seed")" || true
if grep -Eqi "live-build installs this file" <<<"$out" && [[ ! -f "$iso_copy/image-buildkeyimage.iso" ]]; then
  ok "a build key live-build failed to remove stops the image"
else
  bad "the surviving build key got through: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
rm -f "$seed/trusted.gpg.d/mori.key.chroot.asc"
printf 'deb https://download.cutefish.org/debian trixie-nightly main\n' > "$seed/sources.list.d/cutefish.list"
rm -rf "$iso_copy/chroot"
out="$(run_build foreignsourceimage LB_SEED="$seed")" || true
if grep -Eqi "neither Debian's nor Mori's" <<<"$out" && [[ ! -f "$iso_copy/image-foreignsourceimage.iso" ]]; then
  ok "a third-party apt source in the finished tree stops the image"
else
  bad "a foreign source in the finished tree got through: $(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
rm -rf "$iso_copy/chroot" "$seed"

say
say "iso archive wiring: $passed passed, $failed failed"
(( failed == 0 )) || exit 1
